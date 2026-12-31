/**
Editorial Engine (pretext `pages/demos/editorial-engine.ts`): a dark
magazine page whose text flows, every frame, around five glowing orbs that
drift, bounce and push each other apart, and that the reader can drag or
pause.

The headline is fitted by binary search (no line may break inside a word,
and it may take at most a quarter of the page). The body, one flow, runs
through three, two or one columns behind a three-line drop cap; two pull
quotes interrupt the first two columns. Each line band subtracts what the
orbs and boxes block from its column and fills every slot left, left to
right, with `nextLine` at the slot's width, passing over a slot that would
split a word the column holds whole; the cursor runs on from column to
column.
*/
module pages.editorial;

import core.time : MonoTime;
import std.algorithm : max, min, sort;
import std.math : abs, ceil, floor, round, sqrt;

import sparkles.input : Event, match, PointerAction, PointerEvent;
import sparkles.text_layout;
import sparkles.ui.image : ImageHandle;

import kit;
import pages.editorial_text : bodyText, headlineText, pullquoteTexts;
import raster : Raster, Stop;
import wrap_geometry : carveTextLineSlots, circleIntervalForBand, Interval, Slots;

private enum bodyLineHeight = 30.0, gutterWide = 48.0, colGapWide = 40.0, bottomGapWide = 20.0;
private enum dropCapLines = 3, minSlotWidth = 50.0, narrowBreakpoint = 760.0;
private enum gutterNarrow = 20.0, colGapNarrow = 20.0, bottomGapNarrow = 16.0;
private enum narrowOrbScale = 0.58, narrowActiveOrbs = 3;
private enum pqLineHeight = 27.0, dropCapSize = bodyLineHeight * dropCapLines - 4;
private enum headlineLetterSpacing = -0.5;

/// What `fillSlot` did with a slot.
package enum SlotFill
{
    placed, /// `line` goes in the slot.
    passed, /// The slot would split a word the column holds whole: leave it empty.
    exhausted, /// The text has ended.
}

/**
The line `nextLine` lays from `cursor` in a slot `slotWidth` wide, unless
it would end inside a word that a line `columnWidth` wide holds whole: a
slot narrowed by an orb is passed over then, and the word waits for a
wider one, later in the band or in a band below. Only a word longer than
the column itself is split. Pretext lays every slot as it comes
(editorial-engine.ts:408-421), so a narrow slot beside an orb cut words in
two.
*/
package SlotFill fillSlot(ref const Prepared p, double slotWidth, double columnWidth, Cursor cursor,
    out LineRange line) @safe pure nothrow @nogc
{
    if (!nextLine(p, cast(float) slotWidth, cursor, line))
        return SlotFill.exhausted;
    // A line holds at least one cluster, so it can overfill the slot, even
    // ending between words: that is no proof of fit.
    const overfull = line.width > cast(float) slotWidth;
    if (line.end.cluster == 0 && !overfull)
        return SlotFill.placed;
    LineRange full;
    nextLine(p, cast(float) columnWidth, cursor, full);
    // A word the column cannot hold either overfills or splits wherever it
    // lands; one it holds waits for a wider slot.
    if (full.width > cast(float) columnWidth)
        return SlotFill.placed;
    return !overfull && full.end.cluster != 0 ? SlotFill.placed : SlotFill.passed;
}

private struct OrbDef
{
    double fx, fy, r, vx, vy;
    uint colour;
}

// editorial-engine.ts:227-233
private immutable OrbDef[5] orbDefs = [
    OrbDef(0.52, 0.22, 110, 24, 16, 0xc4a35a),
    OrbDef(0.18, 0.48, 85, -19, 26, 0x648cff),
    OrbDef(0.74, 0.58, 95, 16, -21, 0xe86482),
    OrbDef(0.38, 0.72, 75, -26, -14, 0x50c88c),
    OrbDef(0.86, 0.18, 65, -13, 19, 0x9664dc),
];

private struct Orb
{
    double x = 0, y = 0, r = 0, vx = 0, vy = 0;
    bool paused;
}

private struct Placement
{
    size_t col;
    double yFrac, wFrac;
    bool right;
}

// editorial-engine.ts:253-256
private immutable Placement[2] placements = [Placement(0, 0.48, 0.52, true), Placement(1, 0.32, 0.5, false)];

private struct RectObstacle
{
    double x = 0, y = 0, w = 0, h = 0;
}

private struct Placed
{
    double x = 0, y = 0;
    LineRange line;
}

private struct PullquoteBox
{
    RectObstacle rect;
    size_t col, index;
    Placed[] lines;
}

private struct Drag
{
    size_t orb;
    double startPointerX = 0, startPointerY = 0, startOrbX = 0, startOrbY = 0;
}

final class Editorial : Page
{
    private Paragraph body_, headline_, probe_, dropCap_;
    private Paragraph[2] pullquotes_;
    private bool ready_;
    private Orb[orbDefs.length] orbs_;
    private bool placed_;
    private bool dragging_;
    private Drag drag_;
    private double pointerX_ = -9999, pointerY_ = -9999;

    // The fitted headline, cached by what it was fitted to.
    private double fitWidth_ = -1, fitHeight_ = -1, fitMax_ = -1, headlineSize_ = 24;
    private Placed[] headlineLines_;
    private double dropCapWidth_ = 0;

    private Placed[] bodyLines_;
    private PullquoteBox[] pullquoteBoxes_;

    // Images: each orb's gradient (and its paused copy), and the page's backdrop.
    private ubyte[][orbDefs.length * 2] orbPixels_;
    private ImageHandle[orbDefs.length * 2] orbImages_;
    private enum orbSide = 128;
    private ubyte[] backdropPixels_;
    private ImageHandle backdrop_;
    private int backdropW_, backdropH_;

    string name() => "Editorial Engine";
    string blurb() => "Text reflowing around draggable glowing orbs, through columns, a drop cap and pull quotes.";
    string credit() => "Pretext demo by Maxwell Ingham (@somnai_dreams)";

    private static Style bodyStyle() => Style(Family.serif, 18);
    private static Style pullquoteStyle() => Style(Family.serif, 19, 400, true);
    private static Style headlineStyle(double size) => Style(Family.serif, size, 700, false, headlineLetterSpacing);
    private static Style dropCapStyle() => Style(Family.serif, dropCapSize, 700);

    private void setUp(ref Frame f)
    {
        auto kit = f.kit;
        kit.prepare(body_, bodyText, bodyStyle);
        foreach (i, t; pullquoteTexts)
            kit.prepare(pullquotes_[i], t, pullquoteStyle);
        kit.prepare(dropCap_, bodyText[0 .. 1], dropCapStyle);
        dropCapWidth_ = ceil(naturalWidth(dropCap_)) + 10;
        foreach (i, d; orbDefs)
            foreach (paused; 0 .. 2)
            {
                orbPixels_[i * 2 + paused] = orbGradient(d.colour, paused ? 0.45 : 1);
                orbImages_[i * 2 + paused] = kit.addImage(orbPixels_[i * 2 + paused], orbSide, orbSide);
            }
        ready_ = true;
    }

    // The orb's look: `radial-gradient(circle at 35% 35%, c/0.35, c/0.12 55%, transparent 72%)`
    // inside its circle (editorial-engine.ts:235-242).
    private static ubyte[] orbGradient(uint colour, double opacity)
    {
        auto r = Raster(orbSide, orbSide);
        const reach = sqrt(2.0) * 0.65 * orbSide; // to the farthest corner
        const Stop[3] stops = [Stop.of(0, colour, 0.35 * opacity), Stop.of(0.55, colour, 0.12 * opacity),
            Stop.of(0.72, colour, 0)];
        r.radial(0.35 * orbSide, 0.35 * orbSide, reach, reach, stops[]);
        r.clipCircle(orbSide / 2.0, orbSide / 2.0, orbSide / 2.0);
        ubyte[] px;
        return r.toRgba(px);
    }

    // The page's `radial-gradient(ellipse at 50% 40%, #0f0f14, #0a0a0c)`, at a sixth of its size.
    private void backdrop(Kit kit, double w, double h)
    {
        const bw = max(8, cast(int) (w / 6)), bh = max(8, cast(int) (h / 6));
        if (bw == backdropW_ && bh == backdropH_)
            return;
        auto r = Raster(bw, bh);
        // An ellipse at farthest-corner: the 50%/40% centre's corner is √2 times its sides' reach.
        const Stop[2] stops = [Stop.of(0, 0x0f0f14, 1), Stop.of(1, 0x0a0a0c, 1)];
        r.radial(bw * 0.5, bh * 0.4, bw * 0.5 * sqrt(2.0), bh * 0.6 * sqrt(2.0), stops[]);
        r.toRgba(backdropPixels_);
        if (backdropW_ == 0)
            backdrop_ = kit.addImage(backdropPixels_, bw, bh);
        else
            kit.replaceImage(backdrop_, backdropPixels_, bw, bh);
        backdropW_ = bw;
        backdropH_ = bh;
    }

    /**
    The largest headline size from 20 to `maxSize` whose lines at `maxWidth`
    break only between words and stand no taller than `maxHeight`
    (editorial-engine.ts:313-349).
    */
    private void fitHeadline(Kit kit, double maxWidth, double maxHeight, double maxSize)
    {
        if (maxWidth == fitWidth_ && maxHeight == fitHeight_ && maxSize == fitMax_)
            return;
        fitWidth_ = maxWidth;
        fitHeight_ = maxHeight;
        fitMax_ = maxSize;
        int lo = 20, hi = cast(int) maxSize, best = lo;
        while (lo <= hi)
        {
            const size = (lo + hi) / 2;
            const lineHeight = round(size * 0.93);
            kit.prepare(probe_, headlineText, headlineStyle(size));
            if (!breaksInsideWord(probe_, maxWidth)
                && layout(probe_, cast(float) maxWidth, cast(float) lineHeight).height <= maxHeight)
            {
                best = size;
                lo = size + 1;
            }
            else
                hi = size - 1;
        }
        headlineSize_ = best;
        kit.prepare(headline_, headlineText, headlineStyle(best));
        const lineHeight = round(best * 0.93);
        headlineLines_.length = 0;
        headlineLines_.assumeSafeAppend;
        walkLines!((in LineRange l) {
            headlineLines_ ~= Placed(0, headlineLines_.length * lineHeight, l);
        })(headline_, cast(float) maxWidth);
    }

    // A line that ends inside a word: the cluster after its end is mid-segment.
    private static bool breaksInsideWord(ref const Prepared p, double maxWidth)
    {
        bool found;
        walkLines!((in LineRange l) { found |= l.end.cluster != 0; })(p, cast(float) maxWidth);
        return found;
    }

    /**
    Fills a column band by band from `cursor` (editorial-engine.ts:351-430):
    every slot the obstacles leave, left to right, or the widest one alone
    when `singleSlot`.
    */
    private Cursor layoutColumn(ref const Prepared p, Cursor cursor, double regionX, double regionY,
        double regionW, double regionH, double lineHeight, const(Orb)[] orbs, double orbScale, double hPad,
        double vPad, const(RectObstacle)[] rects, bool singleSlot)
    {
        double lineTop = regionY;
        bool exhausted;
        Interval[16] blocked;
        while (lineTop + lineHeight <= regionY + regionH && !exhausted)
        {
            const bandTop = lineTop, bandBottom = lineTop + lineHeight;
            size_t n;
            foreach (ref o; orbs)
            {
                Interval i;
                if (circleIntervalForBand(o.x, o.y, o.r * orbScale, bandTop, bandBottom, hPad, vPad, i))
                    blocked[n++] = i;
            }
            foreach (r; rects)
            {
                if (bandBottom <= r.y || bandTop >= r.y + r.h)
                    continue;
                blocked[n++] = Interval(r.x, r.x + r.w);
            }
            auto slots = carveTextLineSlots(Interval(regionX, regionX + regionW), blocked[0 .. n], minSlotWidth);
            if (slots.length == 0)
            {
                lineTop += lineHeight;
                continue;
            }
            Interval[maxSlotsHere] ordered;
            size_t count;
            if (singleSlot)
            {
                Interval best = slots[0];
                foreach (s; slots[][1 .. $])
                    if (s.width > best.width || (s.width == best.width && s.left < best.left))
                        best = s;
                ordered[count++] = best;
            }
            else
            {
                foreach (s; slots[])
                    ordered[count++] = s;
                sort!((a, b) => a.left < b.left)(ordered[0 .. count]);
            }
            foreach (s; ordered[0 .. count])
            {
                LineRange line;
                const fill = fillSlot(p, s.width, regionW, cursor, line);
                if (fill == SlotFill.exhausted)
                {
                    exhausted = true;
                    break;
                }
                if (fill == SlotFill.placed)
                {
                    bodyLines_ ~= Placed(round(s.left), round(lineTop), line);
                    cursor = line.end;
                }
            }
            lineTop += lineHeight;
        }
        return cursor;
    }

    private enum maxSlotsHere = 32;

    // The topmost orb under (`x`, `y`), or -1 (editorial-engine.ts:432-441).
    private ptrdiff_t hitOrb(double x, double y, size_t active, double scale) const
    {
        foreach_reverse (i; 0 .. active)
        {
            const o = orbs_[i];
            const r = o.r * scale, dx = x - o.x, dy = y - o.y;
            if (dx * dx + dy * dy <= r * r)
                return i;
        }
        return -1;
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
            setUp(f);
        const pageWidth = f.width, pageHeight = f.height;
        if (!placed_)
        {
            foreach (i, d; orbDefs)
                orbs_[i] = Orb(d.fx * pageWidth, d.fy * pageHeight, d.r, d.vx, d.vy);
            placed_ = true;
        }
        const narrow = pageWidth < narrowBreakpoint;
        const gutter = narrow ? gutterNarrow : gutterWide;
        const colGap = narrow ? colGapNarrow : colGapWide;
        const bottomGap = narrow ? bottomGapNarrow : bottomGapWide;
        const orbScale = narrow ? narrowOrbScale : 1.0;
        const active = narrow ? min(narrowActiveOrbs, orbs_.length) : orbs_.length;
        const dt = f.dt;
        const draggedOrb = dragging_ ? cast(ptrdiff_t) drag_.orb : -1;

        // Physics (editorial-engine.ts:685-742).
        bool stillAnimating;
        foreach (i; 0 .. active)
        {
            auto o = &orbs_[i];
            const r = o.r * orbScale;
            if (o.paused || i == draggedOrb)
                continue;
            stillAnimating = true;
            o.x += o.vx * dt;
            o.y += o.vy * dt;
            if (o.x - r < 0)
            {
                o.x = r;
                o.vx = abs(o.vx);
            }
            if (o.x + r > pageWidth)
            {
                o.x = pageWidth - r;
                o.vx = -abs(o.vx);
            }
            if (o.y - r < gutter * 0.5)
            {
                o.y = r + gutter * 0.5;
                o.vy = abs(o.vy);
            }
            if (o.y + r > pageHeight - bottomGap)
            {
                o.y = pageHeight - bottomGap - r;
                o.vy = -abs(o.vy);
            }
        }
        foreach (i; 0 .. active)
        {
            auto a = &orbs_[i];
            const ar = a.r * orbScale;
            foreach (j; i + 1 .. active)
            {
                auto b = &orbs_[j];
                const br = b.r * orbScale;
                const dx = b.x - a.x, dy = b.y - a.y;
                const dist = sqrt(dx * dx + dy * dy);
                const minDist = ar + br + (narrow ? 12 : 20);
                if (dist >= minDist || dist <= 0.1)
                    continue;
                const force = (minDist - dist) * 0.8;
                const nx = dx / dist, ny = dy / dist;
                if (!a.paused && i != draggedOrb)
                {
                    a.vx -= nx * force * dt;
                    a.vy -= ny * force * dt;
                }
                if (!b.paused && j != draggedOrb)
                {
                    b.vx += nx * force * dt;
                    b.vy += ny * force * dt;
                }
            }
        }
        f.animating |= stillAnimating;

        // Layout (editorial-engine.ts:756-837).
        const t0 = MonoTime.currTime;
        const headlineWidth = min(pageWidth - gutter * 2 - (narrow ? 12 : 0), 1000.0);
        const maxHeadlineHeight = floor(pageHeight * (narrow ? 0.2 : 0.24));
        fitHeadline(kit, headlineWidth, maxHeadlineHeight, narrow ? 38 : 92);
        const headlineLineHeight = round(headlineSize_ * 0.93);
        const headlineHeight = headlineLines_.length * headlineLineHeight;

        const bodyTop = gutter + headlineHeight + (narrow ? 14 : 20);
        const bodyHeight = pageHeight - bodyTop - bottomGap;
        const columnCount = pageWidth > 1000 ? 3 : pageWidth > 640 ? 2 : 1;
        const totalGutter = gutter * 2 + colGap * (columnCount - 1);
        const maxContentWidth = min(pageWidth, 1500.0);
        const columnWidth = floor((maxContentWidth - totalGutter) / columnCount);
        const contentLeft = round((pageWidth - (columnCount * columnWidth + (columnCount - 1) * colGap)) / 2);
        const dropCapRect = RectObstacle(contentLeft - 2, bodyTop - 2, dropCapWidth_,
            dropCapLines * bodyLineHeight + 2);

        pullquoteBoxes_.length = 0;
        pullquoteBoxes_.assumeSafeAppend;
        foreach (i, pl; placements)
        {
            if (narrow || pl.col >= columnCount)
                continue;
            const w = round(columnWidth * pl.wFrac);
            const columnX = contentLeft + pl.col * (columnWidth + colGap);
            const x = pl.right ? columnX + columnWidth - w : columnX;
            const y = round(bodyTop + bodyHeight * pl.yFrac);
            Placed[] lines;
            walkLines!((in LineRange l) {
                lines ~= Placed(x + 20, y + 8 + lines.length * pqLineHeight, l);
            })(pullquotes_[i], cast(float) (w - 20));
            pullquoteBoxes_ ~= PullquoteBox(RectObstacle(x, y, w, lines.length * pqLineHeight + 16), pl.col, i,
                lines);
        }

        bodyLines_.length = 0;
        bodyLines_.assumeSafeAppend;
        // The drop cap shows the first cluster; the body starts after it (editorial-engine.ts:812).
        auto cursor = Cursor(0, 1);
        foreach (col; 0 .. columnCount)
        {
            const columnX = contentLeft + col * (columnWidth + colGap);
            RectObstacle[4] rects;
            size_t nr;
            if (col == 0)
                rects[nr++] = dropCapRect;
            foreach (ref b; pullquoteBoxes_)
                if (b.col == col)
                    rects[nr++] = b.rect;
            cursor = layoutColumn(body_, cursor, columnX, bodyTop, columnWidth, bodyHeight, bodyLineHeight,
                orbs_[0 .. active], orbScale, narrow ? 10 : 14, narrow ? 2 : 4, rects[0 .. nr], narrow);
        }
        f.layoutMicros += (MonoTime.currTime - t0).total!"nsecs" / 1000.0;

        // Paint, in the page's stacking order.
        const ox = f.x, oy = f.y;
        backdrop(kit, pageWidth, pageHeight);
        kit.image(backdrop_, ox, oy, pageWidth, pageHeight, backdropW_, backdropH_);

        const bs = bodyStyle;
        foreach (ref l; bodyLines_)
            kit.drawLine(body_, l.line, cast(float) (ox + l.x), kit.baselineIn(oy + l.y, bodyLineHeight, bs),
                rgb(0xe8e4dc));

        const ds = dropCapStyle;
        kit.drawLine(dropCap_, firstLine(dropCap_), cast(float) (ox + contentLeft),
            kit.baselineIn(oy + bodyTop, dropCapSize, ds), rgb(0xc4a35a));

        const ps = pullquoteStyle;
        foreach (ref b; pullquoteBoxes_)
        {
            kit.fill(ox + b.rect.x, oy + b.rect.y, 3, b.rect.h, rgb(0x6b5a3d));
            foreach (ref l; b.lines)
                kit.drawLine(pullquotes_[b.index], l.line, cast(float) (ox + l.x),
                    kit.baselineIn(oy + l.y, pqLineHeight, ps), rgb(0xb8a070));
        }

        const hs = headlineStyle(headlineSize_);
        foreach (ref l; headlineLines_)
            kit.drawLine(headline_, l.line, cast(float) (ox + gutter + l.x),
                kit.baselineIn(oy + gutter + l.y, headlineLineHeight, hs), rgb(0xffffff));

        foreach (i; 0 .. active)
        {
            const o = orbs_[i];
            const r = o.r * orbScale, c = orbDefs[i].colour, k = o.paused ? 0.45 : 1.0;
            // box-shadow: 0 0 60px 15px c/0.18, 0 0 120px 40px c/0.07
            kit.shadow(ox + o.x - r, oy + o.y - r, 2 * r, 2 * r, r, 120, 40, rgb(c, cast(float) (0.07 * k)));
            kit.shadow(ox + o.x - r, oy + o.y - r, 2 * r, 2 * r, r, 60, 15, rgb(c, cast(float) (0.18 * k)));
            kit.image(orbImages_[i * 2 + (o.paused ? 1 : 0)], ox + o.x - r, oy + o.y - r, 2 * r, 2 * r, orbSide,
                orbSide);
        }

        if (!narrow)
        {
            enum hint = "Drag the orbs · Click to pause · No DOM text measurement";
            const hst = Style(Family.sans, 13);
            const w = kit.width(hint, hst) + 36;
            const hx = ox + (pageWidth - w) / 2, hy = oy + 16;
            kit.rounded(hx, hy, w, 29, 14.5, rgb(0x000000, 0.45f));
            kit.text(hint, hst, hx + 18, kit.baselineIn(hy + 8, 13, hst), rgb(0xffffff, 0.22f));
            f.creditDrawn = true;
            kit.textRight(credit, Style(Family.sans, 11), ox + pageWidth - 16,
                oy + pageHeight - 14, rgb(0xffffff, 0.28f));
        }

        // The pointer's shape (editorial-engine.ts:847-848).
        const hovered = hitOrb(f.pointerX - ox, f.pointerY - oy, active, orbScale);
        // A held orb grabs, a hovered one can be (`INP29`).
        f.cursor = dragging_ || hovered >= 0 ? Affordance.drag : Affordance.inert;
        f.cursorHeld = dragging_;
    }

    // The one line of a short prepared label.
    private static LineRange firstLine(ref const Prepared p)
    {
        LineRange line;
        nextLine(p, float.infinity, Cursor.init, line);
        return line;
    }

    void event(ref Frame f, in Event e)
    {
        const narrow = f.width < narrowBreakpoint;
        const active = narrow ? min(narrowActiveOrbs, orbs_.length) : orbs_.length;
        const scale = narrow ? narrowOrbScale : 1.0;
        e.match!(
            (in PointerEvent p) {
                const x = p.pos.x - f.x, y = p.pos.y - f.y;
                // editorial-engine.ts:640-683
                final switch (p.action)
                {
                case PointerAction.press:
                {
                    const hit = hitOrb(x, y, active, scale);
                    if (hit >= 0)
                    {
                        dragging_ = true;
                        drag_ = Drag(hit, x, y, orbs_[hit].x, orbs_[hit].y);
                    }
                    break;
                }
                case PointerAction.move:
                case PointerAction.drag:
                    if (dragging_)
                    {
                        orbs_[drag_.orb].x = drag_.startOrbX + (x - drag_.startPointerX);
                        orbs_[drag_.orb].y = drag_.startOrbY + (y - drag_.startPointerY);
                    }
                    break;
                case PointerAction.release:
                case PointerAction.leave:
                    if (dragging_)
                    {
                        const dx = x - drag_.startPointerX, dy = y - drag_.startPointerY;
                        auto o = &orbs_[drag_.orb];
                        if (p.action == PointerAction.release && dx * dx + dy * dy < 16)
                            o.paused = !o.paused;
                        dragging_ = false;
                    }
                    break;
                }
            },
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

@("pages.editorial.fillSlot")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Prepared p;
    fixed(e, p, "ab conventional cd");
    LineRange line;
    // "ab " fits 20 px; the slot ends there, between words.
    assert(fillSlot(p, 20, 200, Cursor.init, line) == SlotFill.placed);
    assert(lineText(p, line) == "ab");
    // "conventional" (60 px) splits in a 30 px slot but fits the column: passed.
    const word = line.end;
    assert(fillSlot(p, 30, 200, word, line) == SlotFill.passed);
    assert(fillSlot(p, 60, 200, word, line) == SlotFill.placed);
    assert(lineText(p, line) == "conventional");
    // A word longer than the column splits wherever it lands.
    assert(fillSlot(p, 30, 40, word, line) == SlotFill.placed);
    assert(lineText(p, line) == "conven" && line.end.cluster != 0);
    // Past the end there is no line.
    fixed(e, p, "ab");
    assert(fillSlot(p, 30, 200, Cursor.init, line) == SlotFill.placed);
    assert(fillSlot(p, 30, 200, line.end, line) == SlotFill.exhausted);
}

@("pages.editorial.fillSlot.overfull")
@safe nothrow @nogc unittest
{
    TextEngine e;
    Prepared p;
    // "x" (5 px) ends at a word boundary but overfills a 4 px slot: a
    // 10 px column holds it, so the slot is passed over.
    fixed(e, p, "x");
    LineRange line;
    assert(fillSlot(p, 4, 10, Cursor.init, line) == SlotFill.passed);
    assert(fillSlot(p, 5, 10, Cursor.init, line) == SlotFill.placed);
    // A word the column cannot hold either overfills wherever it lands.
    assert(fillSlot(p, 4, 4, Cursor.init, line) == SlotFill.placed);
    assert(lineText(p, line) == "x");
}
