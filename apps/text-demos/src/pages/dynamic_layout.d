/**
Dynamic Layout (pretext `pages/demos/dynamic-layout.ts`): a fixed-viewport
magazine spread. The headline, fitted so no word breaks, routes around the
lower-left emblem; the author line takes the first slot beside it wide
enough; the left column flows around that emblem, and the right column
continues from the left column's cursor around the headline's lines and
both emblems. Each emblem's wrap hull comes from its own alpha raster.
Clicking an emblem spins it half a turn, and the text reflows around the
turning hull every frame.

Pretext's essay and its two logos are not ours to reuse: the copy is the
opening of Emerson's "Self-Reliance" (1841, public domain) and the emblems
are original shapes, rasterized here (`emblems`).
*/
module pages.dynamic_layout;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : ceil, floor, PI, round;

import sparkles.input : Event, match, PointerAction, PointerEvent;
import sparkles.text_layout;
import sparkles.ui.image : ImageHandle;

import emblems : DropShadow, Emblem, paintEmblem, paintEmblemParallel;
import kit;
import pages.dynamic_layout_text : bodyText, creditText, headlineText;
import raster : Raster, Stop;
import wrap_geometry : carveTextLineSlots, Interval, isPointInPolygon, makeWrapHull, Point,
    polygonIntervalForBand, Rect, rectIntervalsForBand, transformWrapPoints, WrapHullMode;

private enum bodyLineHeight = 32.0, bodySize = 20.0, bodyLetterSpacing = 0.04;
private enum creditSize = 12.0, creditLetterSpacing = 1.68, narrowCreditLetterSpacing = 1.44, creditLineHeight = 16.0;
private enum hintPillSafeTop = 72.0, minSlotWidth = 24.0, narrowBreakpoint = 760.0, narrowColumnMaxWidth = 430.0;
private enum spinDuration = 0.9;
private enum hullRaster = 320; // wrap-geometry.ts:158, the hull's raster size

private enum paper = 0xf6f0e6, ink = 0x11100d, accent = 0xd97757;

// The two emblems: which shape, its colour, its shadow, its spin direction.
private enum Side : ubyte { left, right }

private struct EmblemLook
{
    Emblem shape;
    uint colour;
    DropShadow shadow; // in CSS px
    double direction;
    int layoutSmooth, hitSmooth;
}

// The lower-left emblem stands where pretext's OpenAI mark does, the upper-right one where its Claude mark does
// (dynamic-layout.ts:214-220, 493-502, and the page's drop shadows).
private immutable EmblemLook[2] looks = [
    EmblemLook(Emblem.flower, 0x2b2a27, DropShadow(26, 34, 0x10100c, 0.14), -1, 6, 3),
    EmblemLook(Emblem.star, accent, DropShadow(24, 32, 0x8c5634, 0.18), 1, 6, 5),
];

// What the headline's size was fitted to.
private struct FitKey
{
    Rect region;
    double pageWidth = -1, cap = 0, gap = 0;
    Rect[2] emblems;
    double[2] angles = 0;
}

private struct Placed
{
    double x = 0, y = 0;
    LineRange line;
    /// The width the line was offered, in the paragraph's units.
    float slot = 0;
}

/**
Whether a headline laid out as `lines`, its layout ending at `end`, fits:
every line breaks between words and keeps within its slot, and the lines
reach the headline's end (a region too short for one line fits nothing).
*/
private bool headlineFits(ref const Prepared p, in Placed[] lines, Cursor end) @safe pure nothrow @nogc
{
    foreach (ref l; lines)
        if (l.line.end.cluster != 0 || l.line.width > l.slot + fitEpsilon)
            return false;
    LineRange rest;
    return !nextLine(p, float.infinity, end, rest);
}

/// The smallest size the headline is fitted at: past it the page draws no title.
private enum minHeadlineSize = 10.0;

/**
The largest size in [`low`, `high`] that `fits`, by bisection, and only
ever a size `fits` accepted. When even `low` does not fit, the minimum
relaxes: the largest in [`floor`, `low`]. When `floor` does not fit
either, there is none, and the result is NaN.
*/
private double largestFitting(Fits)(scope Fits fits, double low, double high, double floor)
{
    // `lo` fits and `hi` does not: the largest fit lies between them.
    double search(double lo, double hi)
    {
        foreach (_; 0 .. 20)
        {
            const size = (lo + hi) / 2;
            if (fits(size))
                lo = size;
            else
                hi = size;
        }
        return lo;
    }

    if (fits(high))
        return high;
    if (fits(low))
        return search(low, high);
    if (floor < low && fits(floor))
        return search(floor, low);
    return double.nan;
}

/// An obstacle a line band meets: a polygon, or a set of rectangles.
private struct BandObstacle
{
    const(Point)[] points;
    const(Rect)[] rects;
    double hPad = 0, vPad = 0;

    void intervals(double top, double bottom, ref Interval[] dst) const
    {
        if (rects.length)
            return rectIntervalsForBand(rects, top, bottom, hPad, vPad, dst);
        Interval i;
        if (polygonIntervalForBand(points, top, bottom, hPad, vPad, i))
            dst ~= i;
    }
}

private struct Spin
{
    double from = 0, to = 0, start = -1;
}

private struct EmblemState
{
    double angle = 0;
    Spin spin;
    Point[] layoutHull, hitHull; // normalized
    Point[] layoutPlaced, hitPlaced; // this frame's
    // The drawn raster, unturned, over its shadow: painted and uploaded
    // when its size changes; the GPU turns it as it draws it.
    ubyte[] pixels;
    ImageHandle image;
    int side;
    Rect rect;
    double margin = 0;
}

final class DynamicLayout : Page
{
    private Paragraph body_, headline_, probe_, credit_, creditNarrow_;
    private bool ready_;
    private double creditWidth_ = 0, creditNarrowWidth_ = 0;
    private EmblemState[2] emblems_;
    private int hovered_ = -1;
    // The gap between the text and the emblems, as a multiple of pretext's
    // paddings (dynamic-layout.ts: 0.82/0.26 and 0.28/0.12 of a line), and
    // the card holding its slider, which the text flows around too.
    private Slider gap_ = Slider("Text gap", 1, 0, 3, 0.05);
    private Rect gapCard_;

    // The headline size, cached by what it was fitted to.
    private FitKey fitKey_;
    private double fitSize_ = 0, preparedSize_ = 0;
    private Placed[] probeLines_;

    private Placed[] headlineLines_, bodyLines_;
    private Rect[] headlineRects_;
    private Interval[] blocked_;

    private ubyte[] atmospherePixels_;
    private ImageHandle atmosphere_;
    private int atmosphereW_, atmosphereH_;

    string name() => "Dynamic Layout";
    string blurb() => "A magazine spread routed around spinning emblems' hulls; one text stream through two columns.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style bodyStyle() => Style(Family.serif, bodySize, 400, false, bodyLetterSpacing);
    private static Style headlineStyle(double size) => Style(Family.serif, size, 700);
    private static Style creditStyle(bool narrow)
        => Style(Family.sans, creditSize, 400, false, narrow ? narrowCreditLetterSpacing : creditLetterSpacing);

    private void setUp(Kit kit)
    {
        kit.prepare(body_, bodyText, bodyStyle);
        kit.prepare(credit_, creditText, creditStyle(false));
        kit.prepare(creditNarrow_, creditText, creditStyle(true));
        creditWidth_ = ceil(naturalWidth(credit_));
        creditNarrowWidth_ = ceil(naturalWidth(creditNarrow_));
        // Hulls from each emblem's own alpha (dynamic-layout.ts:214-220).
        auto px = new ubyte[hullRaster * hullRaster * 4];
        foreach (i, look; looks)
        {
            paintEmblem(look.shape, px, hullRaster, hullRaster / 2.0, look.colour);
            emblems_[i].layoutHull = makeWrapHull(px, hullRaster, hullRaster, look.layoutSmooth, WrapHullMode.mean);
            emblems_[i].hitHull = makeWrapHull(px, hullRaster, hullRaster, look.hitSmooth, WrapHullMode.mean);
            emblems_[i].layoutPlaced = new Point[emblems_[i].layoutHull.length];
            emblems_[i].hitPlaced = new Point[emblems_[i].hitHull.length];
        }
        ready_ = true;
    }

    /*
    The largest headline size whose lines break only between words
    (dynamic-layout.ts:440-458), with two changes. Pretext fits whole
    pixels to the open column, but the lines beside an emblem are narrower:
    a word that fits the column can split there, and as a resize scales
    the size and the emblem together, the line sits on that edge and its
    break flips back and forth. Here the size is continuous and fitted to
    the title as laid out around the emblems. Widths are linear in the
    size (text-layout keeps them in design units), so one preparation at
    `probeSize` answers every size with its slot widths scaled by
    `probeSize / size`. A region too short for the title at the page's
    minimum size takes a smaller one, down to `minHeadlineSize`; below
    that there is no fit, and the size is 0.
    */
    private double fitHeadlineFontSize(Kit kit, in FitKey key, const(BandObstacle)[] obstacles)
    {
        enum probeSize = 64.0;
        if (key == fitKey_)
            return fitSize_;
        if (probe_.length == 0)
            kit.prepare(probe_, headlineText, headlineStyle(probeSize));
        double low = max(22.0, key.pageWidth * 0.026);
        double high = max(low, min(key.cap, 94.4, max(55.2, key.pageWidth * 0.055)));
        bool fits(double size)
        {
            probeLines_.length = 0;
            probeLines_.assumeSafeAppend;
            const end = layoutColumn(probe_, Cursor.init, key.region, size * 0.92, obstacles, Side.left,
                probeLines_, probeSize / size);
            return headlineFits(probe_, probeLines_, end);
        }
        // No size fits (a region too short for a line even at the
        // smallest): 0, and the page draws no title.
        const found = largestFitting(&fits, low, high, minHeadlineSize);
        const best = found == found ? found : 0;
        fitKey_ = key;
        fitSize_ = best;
        return best;
    }

    /**
    Fills `region` band by band from `cursor`, one line per band in the
    widest slot the obstacles leave; ties go to the slot nearer the page's
    outside edge (dynamic-layout.ts:262-329). Appends to `dst`.
    */
    private Cursor layoutColumn(ref const Prepared p, Cursor cursor, Rect region, double lineHeight,
        const(BandObstacle)[] obstacles, Side side, ref Placed[] dst, double widthScale = 1)
    {
        double lineTop = region.y;
        while (lineTop + lineHeight <= region.y + region.height)
        {
            const bandTop = lineTop, bandBottom = lineTop + lineHeight;
            blocked_.length = 0;
            blocked_.assumeSafeAppend;
            foreach (ref o; obstacles)
                o.intervals(bandTop, bandBottom, blocked_);
            const slots = carveTextLineSlots(Interval(region.x, region.x + region.width), blocked_, minSlotWidth);
            if (slots.length == 0)
            {
                lineTop += lineHeight;
                continue;
            }
            Interval slot = slots[0];
            foreach (c; slots[][1 .. $])
            {
                if (c.width > slot.width)
                    slot = c;
                else if (c.width == slot.width && (side == Side.left ? c.left > slot.left : c.left < slot.left))
                    slot = c;
            }
            LineRange line;
            const width = cast(float) (slot.width * widthScale);
            if (!nextLine(p, width, cursor, line))
                break;
            dst ~= Placed(round(slot.left), round(lineTop), line, width);
            cursor = line.end;
            lineTop += lineHeight;
        }
        return cursor;
    }

    // Advances a spin; true while it runs (dynamic-layout.ts:474-485).
    private static bool updateSpin(ref EmblemState e, double now)
    {
        if (e.spin.start < 0)
            return false;
        const progress = min(1.0, (now - e.spin.start) / spinDuration);
        e.angle = e.spin.from + (e.spin.to - e.spin.from) * easeOutCubic(progress);
        if (progress >= 1)
        {
            e.angle = e.spin.to;
            e.spin.start = -1;
            return false;
        }
        return true;
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
            setUp(kit);
        const pageWidth = f.width, pageHeight = f.height, lineHeight = bodyLineHeight;
        foreach (ref e; emblems_)
            f.animating |= updateSpin(e, f.time);

        const t0 = MonoTime.currTime;
        // The spread's geometry (dynamic-layout.ts:531-637).
        const narrow = pageWidth < narrowBreakpoint;
        double gutter, centerGap, columnWidth, creditGap, copyGap, headlineCap = double.infinity;
        Rect headlineRegion;
        if (narrow)
        {
            gutter = round(max(18.0, min(28.0, pageWidth * 0.06)));
            centerGap = 0;
            columnWidth = round(min(pageWidth - gutter * 2, narrowColumnMaxWidth));
            const headlineTop = 28.0, headlineWidth = pageWidth - gutter * 2;
            headlineCap = 48;
            creditGap = round(max(12.0, lineHeight * 0.5));
            copyGap = round(max(18.0, lineHeight * 0.7));
            const rightSize = round(min(92.0, pageWidth * 0.23, pageHeight * 0.11));
            const leftSize = round(min(138.0, pageWidth * 0.34));
            headlineRegion = Rect(gutter, headlineTop, headlineWidth, max(320.0, pageHeight - headlineTop - gutter));
            emblems_[Side.left].rect = Rect(gutter - round(leftSize * 0.22),
                pageHeight - gutter - leftSize + round(leftSize * 0.08), leftSize, leftSize);
            emblems_[Side.right].rect = Rect(pageWidth - gutter - round(rightSize * 0.88), 4, rightSize, rightSize);
        }
        else
        {
            gutter = round(max(52.0, pageWidth * 0.048));
            centerGap = round(max(28.0, pageWidth * 0.025));
            columnWidth = round((pageWidth - gutter * 2 - centerGap) / 2);
            const headlineTop = round(max(42.0, pageWidth * 0.04, hintPillSafeTop));
            const headlineWidth = round(min(pageWidth - gutter * 2, max(columnWidth, pageWidth * 0.5)));
            creditGap = round(max(14.0, lineHeight * 0.6));
            copyGap = round(max(20.0, lineHeight * 0.9));
            const shrinkT = max(0.0, min(1.0, (960 - pageWidth) / 260));
            const leftSize = round(min(400 - shrinkT * 56, pageHeight * 0.43));
            const rightSize = round(max(276.0, min(500.0, pageWidth * 0.355, pageHeight * 0.45)));
            headlineRegion = Rect(gutter, headlineTop, headlineWidth, pageHeight - headlineTop - gutter);
            emblems_[Side.left].rect = Rect(gutter - round(leftSize * 0.3),
                pageHeight - gutter - leftSize + round(leftSize * 0.2), leftSize, leftSize);
            emblems_[Side.right].rect = Rect(pageWidth - round(rightSize * 0.69), -round(rightSize * 0.22),
                rightSize, rightSize);
        }

        // The emblems' hulls where they stand this frame (dynamic-layout.ts:504-529).
        foreach (i, ref e; emblems_)
        {
            transformWrapPoints(e.layoutHull, e.rect, e.angle, e.layoutPlaced);
            transformWrapPoints(e.hitHull, e.rect, e.angle, e.hitPlaced);
        }
        const gap = gap_.value;
        const leftObstacle = BandObstacle(emblems_[Side.left].layoutPlaced, null, round(lineHeight * 0.82 * gap),
            round(lineHeight * 0.26 * gap));
        const rightObstacle = BandObstacle(emblems_[Side.right].layoutPlaced, null, round(lineHeight * 0.28 * gap),
            round(lineHeight * 0.12 * gap));
        // The slider's card: in the lower right, in the rightmost span the
        // emblems (and their gap) leave free in its band, narrowed to fit;
        // the text is then kept off the card.
        const cardHeight = 76.0, cardTop = pageHeight - gutter * 0.5 - cardHeight;
        enum cardMinWidth = 180.0, cardMaxWidth = 280.0;
        blocked_.length = 0;
        blocked_.assumeSafeAppend;
        leftObstacle.intervals(cardTop, cardTop + cardHeight, blocked_);
        rightObstacle.intervals(cardTop, cardTop + cardHeight, blocked_);
        const cardSlots = carveTextLineSlots(Interval(gutter * 0.5, pageWidth - gutter * 0.5), blocked_,
            minSlotWidth);
        Interval cardSlot = Interval(gutter * 0.5, pageWidth - gutter * 0.5);
        bool found;
        foreach_reverse (sl; cardSlots[]) // the rightmost that holds the card at its narrowest
            if (sl.width >= cardMinWidth)
            {
                cardSlot = sl;
                found = true;
                break;
            }
        if (!found) // none does: the widest there is
            foreach (sl; cardSlots[])
                if (!found || sl.width > cardSlot.width)
                {
                    cardSlot = sl;
                    found = true;
                }
        const cardWidth = min(cardMaxWidth, cardSlot.width);
        gapCard_ = Rect(cardSlot.right - cardWidth, cardTop, cardWidth, cardHeight);
        Rect[1] cardRect = [gapCard_];
        const cardObstacle = BandObstacle(null, cardRect[], round(lineHeight * 0.5), round(lineHeight * 0.25));

        // Headline, credit, then the body (dynamic-layout.ts:639-780).
        headlineLines_.length = 0;
        headlineLines_.assumeSafeAppend;
        // The title routes around both emblems, at the gap the slider sets.
        const BandObstacle[2] headlineObstacles = [leftObstacle, rightObstacle];
        // Refitted when what it was fitted to changes, but not mid-spin:
        // the title would breathe with the emblem.
        const spinning = emblems_[0].spin.start >= 0 || emblems_[1].spin.start >= 0;
        const fitKey = FitKey(headlineRegion, pageWidth, headlineCap, gap,
            [emblems_[0].rect, emblems_[1].rect], [emblems_[0].angle, emblems_[1].angle]);
        const headlineFontSize = spinning && fitSize_ > 0 ? fitSize_
            : fitHeadlineFontSize(kit, fitKey, headlineObstacles[]);
        const headlineLineHeight = headlineFontSize * 0.92;
        // A size of 0 is no fit at all: the title is left out, and the
        // credit and body start at the headline region's top.
        if (headlineFontSize > 0)
        {
            if (headlineFontSize != preparedSize_)
            {
                kit.prepare(headline_, headlineText, headlineStyle(headlineFontSize));
                preparedSize_ = headlineFontSize;
            }
            layoutColumn(headline_, Cursor.init, headlineRegion, headlineLineHeight, headlineObstacles[],
                Side.left, headlineLines_);
        }
        headlineRects_.length = 0;
        headlineRects_.assumeSafeAppend;
        double headlineBottom = headlineRegion.y;
        foreach (ref l; headlineLines_)
        {
            headlineRects_ ~= Rect(l.x, l.y, ceil(l.line.width), headlineLineHeight);
            headlineBottom = max(headlineBottom, l.y + headlineLineHeight);
        }
        const creditTop = headlineBottom + creditGap;
        const creditRegion = Rect(gutter + 4, creditTop, headlineRegion.width, creditLineHeight);
        const copyTop = creditTop + creditLineHeight + copyGap;

        blocked_.length = 0;
        blocked_.assumeSafeAppend;
        leftObstacle.intervals(creditRegion.y, creditRegion.y + creditRegion.height, blocked_);
        rightObstacle.intervals(creditRegion.y, creditRegion.y + creditRegion.height, blocked_);
        const creditSlots = carveTextLineSlots(Interval(creditRegion.x, creditRegion.x + creditRegion.width),
            blocked_, minSlotWidth);
        // When no slot fits, the credit is not drawn rather than drawn over an emblem.
        double creditLeft = double.nan;
        foreach (s; creditSlots[])
            if (s.width >= (narrow ? creditNarrowWidth_ : creditWidth_))
            {
                creditLeft = round(s.left);
                break;
            }

        bodyLines_.length = 0;
        bodyLines_.assumeSafeAppend;
        size_t leftCount;
        if (narrow)
        {
            const region = Rect(round((pageWidth - columnWidth) / 2), copyTop, columnWidth,
                max(0.0, pageHeight - copyTop - gutter));
            const BandObstacle[3] obstacles = [rightObstacle, leftObstacle, cardObstacle];
            layoutColumn(body_, Cursor.init, region, lineHeight, obstacles[], Side.left, bodyLines_);
            leftCount = bodyLines_.length;
        }
        else
        {
            const leftRegion = Rect(gutter, copyTop, columnWidth, pageHeight - copyTop - gutter);
            const rightRegion = Rect(gutter + columnWidth + centerGap, headlineRegion.y, columnWidth,
                pageHeight - headlineRegion.y - gutter);
            const titleObstacle = BandObstacle(null, headlineRects_, round(lineHeight * 0.95), round(lineHeight * 0.3));
            const BandObstacle[1] leftObstacles = [leftObstacle];
            const cursor = layoutColumn(body_, Cursor.init, leftRegion, lineHeight, leftObstacles[], Side.left,
                bodyLines_);
            leftCount = bodyLines_.length;
            const BandObstacle[4] rightObstacles = [titleObstacle, rightObstacle, leftObstacle, cardObstacle];
            layoutColumn(body_, cursor, rightRegion, lineHeight, rightObstacles[], Side.right, bodyLines_);
        }
        f.layoutMicros += (MonoTime.currTime - t0).total!"nsecs" / 1000.0;

        // Hover against this frame's hit hulls (dynamic-layout.ts:834-842).
        const px = f.pointerX - f.x, py = f.pointerY - f.y;
        hovered_ = px != px ? -1 : isPointInPolygon(emblems_[Side.left].hitPlaced, px, py) ? Side.left
            : isPointInPolygon(emblems_[Side.right].hitPlaced, px, py) ? Side.right : -1;
        if (hovered_ >= 0)
            f.cursor = Affordance.activate;

        // Paint: paper, atmosphere, text, emblems, the hint.
        const ox = f.x, oy = f.y;
        kit.fill(ox, oy, pageWidth, pageHeight, rgb(paper));
        atmosphere(kit, pageWidth, pageHeight);
        kit.image(atmosphere_, ox - pageWidth * 0.1, oy - pageHeight * 0.1, pageWidth * 1.2, pageHeight * 1.2,
            atmosphereW_, atmosphereH_);

        const hs = headlineStyle(headlineFontSize);
        foreach (ref l; headlineLines_)
            kit.drawLine(headline_, l.line, cast(float) (ox + l.x), kit.baselineIn(oy + l.y, headlineLineHeight, hs),
                rgb(ink));
        if (creditLeft == creditLeft)
        {
            auto credit = narrow ? &creditNarrow_ : &credit_;
            kit.drawLine(*credit, firstLine(*credit), cast(float) (ox + creditLeft),
                kit.baselineIn(oy + creditTop, creditLineHeight, creditStyle(narrow)), rgb(ink, 0.58f));
        }
        const bs = bodyStyle;
        foreach (ref l; bodyLines_)
        {
            const hover = px >= l.x && px < l.x + l.line.width && py >= l.y && py < l.y + lineHeight;
            kit.drawLine(body_, l.line, cast(float) (ox + l.x), kit.baselineIn(oy + l.y, lineHeight, bs),
                rgb(hover ? accent : ink));
        }

        foreach (i, ref e; emblems_)
            drawEmblem(kit, e, looks[i], ox, oy);

        // The gap slider's card.
        {
            const c = gapCard_;
            kit.shadow(ox + c.x, oy + c.y, c.width, c.height, 14, 28, 0, rgb(ink, 0.14f), 0, 10);
            kit.rounded(ox + c.x, oy + c.y, c.width, c.height, 14, rgb(paper, 0.96f));
            const label = format!"%.2f× · %.0f px"(gap, round(lineHeight * 0.82 * gap));
            gap_.draw(kit, cast(int) (ox + c.x + 16), cast(int) (oy + c.y + 10), cast(int) (c.width - 32),
                rgb(ink), rgb(accent), label);
            // The demo's author, under the slider.
            const cst = Style(Family.sans, 11);
            kit.text(credit, cst, ox + c.x + 16, oy + c.y + c.height - 12, rgb(ink, 0.5f));
            f.creditDrawn = true;
        }

        if (!narrow)
        {
            // The hint pill (dynamic-layout.html .hint-pill).
            enum hint = "Everything laid out natively. Resize horizontally and vertically, then click the emblems.";
            const st = Style(Family.sans, 12, 500, false, 12 * 0.015);
            const w = kit.width(hint, st) + 32, h = 12 * 1.2 + 21;
            const hx = ox + (pageWidth - w) / 2, hy = oy + 16;
            kit.shadow(hx, hy, w, h, h / 2, 32, 0, rgb(ink, 0.16f), 0, 14);
            kit.rounded(hx, hy, w, h, h / 2, rgb(ink, 0.94f));
            kit.text(hint, st, hx + 16, kit.baselineIn(hy + 10, 12 * 1.2, st), rgb(paper, 0.96f));
        }
    }

    // Draws an emblem from its raster, painted again only when its size
    // changed, turned to its angle as it is drawn.
    private void drawEmblem(Kit kit, ref EmblemState e, in EmblemLook look, double ox, double oy)
    {
        const scale = min(kit.scale, 2.0);
        e.margin = look.shadow.dy + look.shadow.blur;
        const side = cast(int) round((e.rect.width + 2 * e.margin) * scale);
        if (side != e.side)
        {
            const fresh = e.pixels.length == 0;
            const s = DropShadow(look.shadow.dy * scale, look.shadow.blur * scale, look.shadow.colour, look.shadow.alpha);
            e.pixels = new ubyte[side * side * 4];
            paintEmblemParallel(look.shape, e.pixels, side, e.rect.width / 2 * scale, look.colour, s);
            if (fresh)
                e.image = kit.addImage(e.pixels, side, side);
            else
                kit.replaceImage(e.image, e.pixels, side, side);
            e.side = side;
        }
        kit.imageTurned(e.image, ox + e.rect.x - e.margin, oy + e.rect.y - e.margin, e.rect.width + 2 * e.margin,
            e.rect.height + 2 * e.margin, e.angle, side, side);
    }

    // The page's two atmosphere layers (dynamic-layout.html .atmosphere), over its −10% inset box, at a sixth.
    private void atmosphere(Kit kit, double w, double h)
    {
        const bw = max(8, cast(int) (w * 1.2 / 6)), bh = max(8, cast(int) (h * 1.2 / 6));
        if (bw == atmosphereW_ && bh == atmosphereH_)
            return;
        auto r = Raster(bw, bh);
        // .atmosphere--left: the second background first, the first over it.
        const Stop[2] l2 = [Stop.of(0, 0x394e7c, 0.07), Stop.of(0.76, 0x394e7c, 0)];
        r.radial(bw * 0.28, bh * 0.64, bw * 0.44, bh * 0.34, l2[]);
        const Stop[2] l1 = [Stop.of(0, 0x2d5880, 0.16), Stop.of(0.69, 0x2d5880, 0)];
        r.radial(bw * 0.16, bh * 0.82, bw * 0.62, bh * 0.54, l1[]);
        // .atmosphere--right.
        const Stop[4] r2 = [Stop.of(0, accent, 0.055), Stop.of(0.24, accent, 0.02), Stop.of(0.42, accent, 0),
            Stop.of(1, 0x2d5880, 0.045)];
        r.linear(135, r2[]);
        const Stop[2] r1 = [Stop.of(0, accent, 0.18), Stop.of(0.7, accent, 0)];
        r.radial(bw * 0.86, bh * 0.16, bw * 0.58, bh * 0.48, r1[]);
        r.toRgba(atmospherePixels_);
        if (atmosphereW_ == 0)
            atmosphere_ = kit.addImage(atmospherePixels_, bw, bh);
        else
            kit.replaceImage(atmosphere_, atmospherePixels_, bw, bh);
        atmosphereW_ = bw;
        atmosphereH_ = bh;
    }

    private static LineRange firstLine(ref const Prepared p)
    {
        LineRange line;
        nextLine(p, float.infinity, Cursor.init, line);
        return line;
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in PointerEvent p) {
                // The gap slider first: a drag on it is not a click on an emblem.
                const cx = p.pos.x - f.x, cy = p.pos.y - f.y;
                const onCard = cx >= gapCard_.x && cx < gapCard_.x + gapCard_.width && cy >= gapCard_.y
                    && cy < gapCard_.y + gapCard_.height;
                gap_.event(p);
                if (onCard || gap_.dragging)
                    return;
                // A click spins the emblem under it by half a turn (dynamic-layout.ts:844-850, 493-502).
                if (p.action != PointerAction.release)
                    return;
                const x = p.pos.x - f.x, y = p.pos.y - f.y;
                foreach (i, ref em; emblems_)
                    if (isPointInPolygon(em.hitPlaced, x, y))
                    {
                        em.spin = Spin(em.angle, em.angle + looks[i].direction * PI, f.time);
                        break;
                    }
            },
            (in _) {},
        );
    }
}

@("pages.dynamic_layout.headlineFits")
@system unittest
{
    TextEngine e;
    Prepared p;
    assert(prepare(e, p, "Dynamic layout", Font(FontStack(e.fixedFace(500).value), 10)).hasValue);
    // A region too short for a line places none: nothing of the title shows.
    assert(!headlineFits(p, null, Cursor.init));
    // Both words, each on a line of its own within its slot.
    Placed[] lines;
    Cursor at;
    LineRange line;
    while (nextLine(p, 40, at, line))
    {
        lines ~= Placed(0, 0, line, 40);
        at = line.end;
    }
    assert(lines.length == 2 && headlineFits(p, lines, at));
    // Only the first of them: the rest of the title is left out.
    assert(!headlineFits(p, lines[0 .. 1], lines[0].line.end));
    // A word wider than its slot, kept whole: it overflows.
    lines[0].slot = 20;
    assert(!headlineFits(p, lines, at));
}

@("pages.dynamic_layout.largestFitting")
@safe unittest
{
    import std.math : isNaN;

    // A 16 px headline region holds one line up to 16 / 0.92 px: the
    // minimum, 23.4 px, does not fit, so the search relaxes it.
    bool oneLine(double s) => s * 0.92 <= 16;
    const s = largestFitting(&oneLine, 23.4, 60, minHeadlineSize);
    assert(oneLine(s) && s > 16 / 0.92 - 0.01, "a size that fits, below the minimum");
    // Nothing fits even at the floor: no size, rather than an unchecked one.
    bool never(double) => false;
    assert(largestFitting(&never, 23.4, 60, minHeadlineSize).isNaN);
    // The top of the range fits: it is taken.
    bool always(double) => true;
    assert(largestFitting(&always, 23.4, 60, minHeadlineSize) == 60);
    // Between the bounds, the answer is a size that passed.
    bool upTo40(double s) => s <= 40;
    const t = largestFitting(&upTo40, 23.4, 60, minHeadlineSize);
    assert(upTo40(t) && t > 39.99);
}
