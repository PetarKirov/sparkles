/**
Obstacle-aware line routing: the geometry pretext's Editorial Engine and
Dynamic Layout demos lay text out with (pretext
`pages/demos/wrap-geometry.ts`, plus the editorial page's circle bands).

A page asks, for every line band (a line's top and bottom), which horizontal
intervals the obstacles block; $(LREF carveTextLineSlots) subtracts them
from the column and keeps the slots wide enough for text; the page then
fills a slot with `nextLine` at the slot's width. Obstacles are circles,
rectangles, or polygons: the hull of an image's alpha ($(LREF makeWrapHull)),
moved, scaled and turned with $(LREF transformWrapPoints).
*/
module wrap_geometry;

import std.algorithm : sort;
import std.math : ceil, cos, floor, sin, sqrt;

@safe:

/// A horizontal span, `left` to `right`.
struct Interval
{
    double left = 0, right = 0;

    /// Its width.
    double width() const pure nothrow @nogc => right - left;
}

/// A point.
struct Point
{
    double x = 0, y = 0;
}

/// An axis-aligned rectangle.
struct Rect
{
    double x = 0, y = 0, width = 0, height = 0;
}

/// The most slots one band can be carved into.
enum maxSlots = 32;

/// A band's text slots, left to right as carved: a fixed-size list.
struct Slots
{
    private Interval[maxSlots] items_;
    private size_t length_;

    pure nothrow @nogc:

    /// The slots.
    const(Interval)[] opSlice() const return => items_[0 .. length_];
    /// How many.
    size_t length() const => length_;
    /// The `i`th.
    Interval opIndex(size_t i) const => items_[i];

    private void put(Interval s)
    {
        assert(length_ < maxSlots, "too many slots in one band");
        items_[length_++] = s;
    }
}

/**
The slots of `base` left once every `blocked` interval is cut out of it,
without the slivers narrower than `minWidth` (wrap-geometry.ts:132-151).
*/
Slots carveTextLineSlots(Interval base, scope const(Interval)[] blocked, double minWidth) pure nothrow @nogc
{
    Slots slots;
    slots.put(base);
    foreach (b; blocked)
    {
        Slots next;
        foreach (s; slots[])
        {
            if (b.right <= s.left || b.left >= s.right)
            {
                next.put(s);
                continue;
            }
            if (b.left > s.left)
                next.put(Interval(s.left, b.left));
            if (b.right < s.right)
                next.put(Interval(b.right, s.right));
        }
        slots = next;
    }
    Slots kept;
    foreach (s; slots[])
        if (s.right - s.left >= minWidth)
            kept.put(s);
    return kept;
}

///
@("wrapGeometry.carveTextLineSlots.splitsAroundBlocked")
@safe pure nothrow @nogc
unittest
{
    const Interval[1] blocked = [Interval(200, 310)];
    const slots = carveTextLineSlots(Interval(80, 420), blocked[], 0);
    assert(slots.length == 2);
    assert(slots[0] == Interval(80, 200));
    assert(slots[1] == Interval(310, 420));
}

@("wrapGeometry.carveTextLineSlots.dropsSlivers")
@safe pure nothrow @nogc
unittest
{
    // Two obstacles leave 0..40, 60..100 and 130..300; the first is a sliver.
    const Interval[2] blocked = [Interval(40, 60), Interval(100, 130)];
    const slots = carveTextLineSlots(Interval(0, 300), blocked[], 50);
    assert(slots.length == 1);
    assert(slots[0] == Interval(130, 300));
}

@("wrapGeometry.carveTextLineSlots.coveredOrMissed")
@safe pure nothrow @nogc
unittest
{
    const Interval[1] covering = [Interval(-10, 500)];
    assert(carveTextLineSlots(Interval(0, 300), covering[], 1).length == 0);
    const Interval[1] outside = [Interval(400, 500)];
    const slots = carveTextLineSlots(Interval(0, 300), outside[], 1);
    assert(slots.length == 1 && slots[0] == Interval(0, 300));
}

/**
The interval a circle at (`cx`, `cy`) of radius `r` blocks in the band
`bandTop`..`bandBottom` grown by `vPad`, widened by `hPad` on both sides:
the circle's widest chord within the band (editorial-engine.ts:142-158).
False when the circle misses the band.
*/
bool circleIntervalForBand(double cx, double cy, double r, double bandTop, double bandBottom, double hPad,
    double vPad, out Interval result) pure nothrow @nogc
{
    const top = bandTop - vPad, bottom = bandBottom + vPad;
    if (top >= cy + r || bottom <= cy - r)
        return false;
    const minDy = cy >= top && cy <= bottom ? 0 : cy < top ? top - cy : cy - bottom;
    if (minDy >= r)
        return false;
    const maxDx = sqrt(r * r - minDy * minDy);
    result = Interval(cx - maxDx - hPad, cx + maxDx + hPad);
    return true;
}

///
@("wrapGeometry.circleIntervalForBand.chord")
@safe pure nothrow @nogc
unittest
{
    Interval i;
    // A band through the centre gets the full diameter.
    assert(circleIntervalForBand(100, 100, 50, 90, 110, 0, 0, i));
    assert(i == Interval(50, 150));
    // A band 30 below the centre: the chord at dy = 30 is 2 · 40 wide.
    assert(circleIntervalForBand(100, 100, 50, 130, 140, 5, 0, i));
    assert(i == Interval(55, 145));
    // A band past the bottom misses.
    assert(!circleIntervalForBand(100, 100, 50, 150, 170, 0, 0, i));
}

/**
The intervals `rects` block in the band, each widened by `hPad`; a rect
counts when the band reaches within `vPad` of it
(wrap-geometry.ts:104-121). Appends to `dst`.
*/
void rectIntervalsForBand(scope const(Rect)[] rects, double bandTop, double bandBottom, double hPad, double vPad,
    ref Interval[] dst) pure nothrow
{
    foreach (r; rects)
    {
        if (bandBottom <= r.y - vPad || bandTop >= r.y + r.height + vPad)
            continue;
        dst ~= Interval(r.x - hPad, r.x + r.width + hPad);
    }
}

///
@("wrapGeometry.rectIntervalsForBand.padded")
@safe pure nothrow
unittest
{
    const Rect[2] rects = [Rect(10, 0, 100, 40), Rect(300, 100, 50, 20)];
    Interval[] blocked;
    rectIntervalsForBand(rects[], 44, 60, 8, 6, blocked);
    assert(blocked == [Interval(2, 118)]);
    blocked = null;
    rectIntervalsForBand(rects[], 44, 60, 8, 2, blocked);
    assert(blocked.length == 0);
}

/**
Whether (`x`, `y`) is inside the polygon `points` (even-odd rule,
wrap-geometry.ts:61-75).
*/
bool isPointInPolygon(scope const(Point)[] points, double x, double y) pure nothrow @nogc
{
    bool inside;
    if (points.length == 0)
        return false;
    for (size_t i = 0, prev = points.length - 1; i < points.length; prev = i++)
    {
        const a = points[i], b = points[prev];
        if ((a.y > y) != (b.y > y) && x < (b.x - a.x) * (y - a.y) / (b.y - a.y) + a.x)
            inside = !inside;
    }
    return inside;
}

///
@("wrapGeometry.isPointInPolygon.concave")
@safe pure nothrow @nogc
unittest
{
    // An L: the notch at the top right is outside.
    static immutable Point[6] l = [Point(0, 0), Point(10, 0), Point(10, 20), Point(20, 20), Point(20, 30),
        Point(0, 30)];
    assert(isPointInPolygon(l[], 5, 5));
    assert(isPointInPolygon(l[], 15, 25));
    assert(!isPointInPolygon(l[], 15, 5));
    assert(!isPointInPolygon(l[], -1, 5));
}

/**
The interval the polygon `points` covers in the band `bandTop`..`bandBottom`
grown by `vPad`: every pixel row's crossings, sampled at its middle, the
leftmost and rightmost kept, widened by `hPad` (wrap-geometry.ts:77-102).
False when the polygon misses the band.
*/
bool polygonIntervalForBand(scope const(Point)[] points, double bandTop, double bandBottom, double hPad,
    double vPad, out Interval result) pure nothrow @nogc
{
    // Rows outside the polygon's extent cross nothing: skip them.
    if (points.length == 0)
        return false;
    double minY = points[0].y, maxY = minY;
    foreach (p; points)
    {
        minY = p.y < minY ? p.y : minY;
        maxY = p.y > maxY ? p.y : maxY;
    }
    const startY = cast(long) floor(bandTop - vPad > minY - 1 ? bandTop - vPad : minY - 1);
    const endY = cast(long) ceil(bandBottom + vPad < maxY + 1 ? bandBottom + vPad : maxY + 1);
    double left = double.infinity, right = -double.infinity;
    double[256] xs;
    for (long y = startY; y <= endY; ++y)
    {
        const n = polygonXsAtY(points, y + 0.5, xs[]);
        for (size_t i = 0; i + 1 < n; i += 2)
        {
            if (xs[i] < left)
                left = xs[i];
            if (xs[i + 1] > right)
                right = xs[i + 1];
        }
    }
    if (left == double.infinity || right == -double.infinity)
        return false;
    result = Interval(left - hPad, right + hPad);
    return true;
}

///
@("wrapGeometry.polygonIntervalForBand.diamond")
@safe pure nothrow @nogc
unittest
{
    // A diamond 100 wide and 100 tall about (50, 50).
    static immutable Point[4] d = [Point(50, 0), Point(100, 50), Point(50, 100), Point(0, 50)];
    Interval i;
    // The band 40..60 holds the widest row, y = 50.5 (x from 0.5 to 99.5).
    assert(polygonIntervalForBand(d[], 40, 60, 0, 0, i));
    assert(i.left == 0.5 && i.right == 99.5);
    // A band near the top: rows 0..10, the widest at y = 10.5.
    assert(polygonIntervalForBand(d[], 0, 10, 2, 0, i));
    assert(i.left == 50 - 10.5 - 2 && i.right == 50 + 10.5 + 2);
    assert(!polygonIntervalForBand(d[], 120, 140, 0, 0, i));
}

// The x of every crossing of the horizontal line at `y`, sorted (wrap-geometry.ts:264-279).
private size_t polygonXsAtY(scope const(Point)[] points, double y, double[] xs) pure nothrow @nogc
{
    size_t n;
    if (points.length == 0)
        return 0;
    Point a = points[$ - 1];
    foreach (b; points)
    {
        if (((a.y <= y && y < b.y) || (b.y <= y && y < a.y)) && n < xs.length)
            xs[n++] = a.x + (y - a.y) * (b.x - a.x) / (b.y - a.y);
        a = b;
    }
    sort(xs[0 .. n]);
    return n;
}

/**
Places a hull normalized to its bounds (0..1 on both axes) in `rect`,
turned by `angle` radians about the rectangle's centre, into `dst`
(wrap-geometry.ts:37-59). Returns the written part of `dst`.
*/
Point[] transformWrapPoints(scope const(Point)[] points, Rect rect, double angle, return Point[] dst)
    pure nothrow @nogc
{
    assert(dst.length >= points.length);
    if (angle == 0)
    {
        foreach (i, p; points)
            dst[i] = Point(rect.x + p.x * rect.width, rect.y + p.y * rect.height);
        return dst[0 .. points.length];
    }
    const cx = rect.x + rect.width / 2, cy = rect.y + rect.height / 2;
    const c = cos(angle), s = sin(angle);
    foreach (i, p; points)
    {
        const lx = (p.x - 0.5) * rect.width, ly = (p.y - 0.5) * rect.height;
        dst[i] = Point(cx + lx * c - ly * s, cy + lx * s + ly * c);
    }
    return dst[0 .. points.length];
}

///
@("wrapGeometry.transformWrapPoints.turns")
@safe pure nothrow @nogc
unittest
{
    import std.math : isClose, PI;
    static immutable Point[2] unit = [Point(0, 0), Point(1, 0.5)];
    Point[2] dst;
    const placed = transformWrapPoints(unit[], Rect(10, 20, 100, 50), 0, dst[]);
    assert(placed[0] == Point(10, 20) && placed[1] == Point(110, 45));
    // A quarter turn about the centre (60, 45): the right middle goes to the bottom middle.
    const turned = transformWrapPoints(unit[], Rect(10, 20, 100, 50), PI / 2, dst[]);
    assert(isClose(turned[1].x, 60, 0, 1e-9) && isClose(turned[1].y, 95, 0, 1e-9));
}

/// How a hull smooths its rows' edges.
enum WrapHullMode : ubyte
{
    /// The mean of the edges within the radius.
    mean,
    /// The outermost edge within the radius.
    envelope,
}

/**
The wrap hull of an RGBA image `width` × `height` (straight alpha): per row,
the leftmost and rightmost pixel with alpha of at least 12; each edge
smoothed over `smoothRadius` rows (`mode`); about 52 rows sampled; left
edges top to bottom, then right edges bottom to top; normalized to the
opaque bounds (wrap-geometry.ts:153-262). Empty when nothing is opaque.
*/
Point[] makeWrapHull(scope const(ubyte)[] rgba, int width, int height, int smoothRadius, WrapHullMode mode)
    pure nothrow
{
    enum alphaThreshold = 12;
    assert(rgba.length >= cast(size_t) width * height * 4);
    auto lefts = new int[height], rights = new int[height];
    int[] validRows;
    foreach (y; 0 .. height)
    {
        int left = -1, right = -1;
        foreach (x; 0 .. width)
        {
            if (rgba[(cast(size_t) y * width + x) * 4 + 3] < alphaThreshold)
                continue;
            if (left == -1)
                left = x;
            right = x;
        }
        lefts[y] = left;
        rights[y] = right == -1 ? -1 : right + 1;
        if (left != -1)
            validRows ~= y;
    }
    if (validRows.length == 0)
        return null;

    double boundLeft = double.infinity, boundRight = -double.infinity;
    const boundTop = validRows[0], boundBottom = validRows[$ - 1];
    foreach (y; validRows)
    {
        if (lefts[y] < boundLeft)
            boundLeft = lefts[y];
        if (rights[y] > boundRight)
            boundRight = rights[y];
    }
    const boundWidth = boundRight - boundLeft > 1 ? boundRight - boundLeft : 1.0;
    const boundHeight = boundBottom - boundTop > 1 ? boundBottom - boundTop : 1.0;

    auto smoothedLefts = new double[height], smoothedRights = new double[height];
    foreach (y; validRows)
    {
        double leftSum = 0, rightSum = 0;
        double leftEdge = double.infinity, rightEdge = -double.infinity;
        int count;
        foreach (offset; -smoothRadius .. smoothRadius + 1)
        {
            const i = y + offset;
            if (i < 0 || i >= height || lefts[i] == -1)
                continue;
            leftSum += lefts[i];
            rightSum += rights[i];
            if (lefts[i] < leftEdge)
                leftEdge = lefts[i];
            if (rights[i] > rightEdge)
                rightEdge = rights[i];
            ++count;
        }
        // `count` is at least 1: row `y` itself is valid.
        final switch (mode)
        {
        case WrapHullMode.envelope:
            smoothedLefts[y] = leftEdge;
            smoothedRights[y] = rightEdge;
            break;
        case WrapHullMode.mean:
            smoothedLefts[y] = leftSum / count;
            smoothedRights[y] = rightSum / count;
            break;
        }
    }

    const step = validRows.length / 52 > 1 ? validRows.length / 52 : 1;
    int[] sampled;
    for (size_t i = 0; i < validRows.length; i += step)
        sampled ~= validRows[i];
    if (sampled[$ - 1] != validRows[$ - 1])
        sampled ~= validRows[$ - 1];

    auto points = new Point[sampled.length * 2];
    foreach (i, y; sampled)
    {
        const ny = (y + 0.5 - boundTop) / boundHeight;
        points[i] = Point((smoothedLefts[y] - boundLeft) / boundWidth, ny);
        points[$ - 1 - i] = Point((smoothedRights[y] - boundLeft) / boundWidth, ny);
    }
    return points;
}

version (unittest)
{
    // A `w` × `h` RGBA raster with alpha where `inside(x, y)`.
    private ubyte[] raster(int w, int h, scope bool delegate(int x, int y) @safe pure nothrow inside) pure nothrow
    {
        auto px = new ubyte[w * h * 4];
        foreach (y; 0 .. h)
            foreach (x; 0 .. w)
                px[(y * w + x) * 4 + 3] = inside(x, y) ? 255 : 0;
        return px;
    }
}

///
@("wrapGeometry.makeWrapHull.rectangle")
@safe pure nothrow
unittest
{
    // An opaque block at columns 10..29, rows 5..24 of a 40 × 30 image.
    const px = raster(40, 30, (x, y) => x >= 10 && x < 30 && y >= 5 && y < 25);
    const hull = makeWrapHull(px, 40, 30, 3, WrapHullMode.mean);
    assert(hull.length == 40); // 20 rows, every one sampled, both edges
    foreach (p; hull[0 .. 20])
        assert(p.x == 0);
    foreach (p; hull[20 .. $])
        assert(p.x == 1);
    assert(hull[0].y == 0.5 / 19 && hull[$ - 1].y == hull[0].y);
}

@("wrapGeometry.makeWrapHull.discSamplesAndSmooths")
@safe pure nothrow
unittest
{
    import std.math : abs;
    // A disc of radius 100 in a 220 × 220 image: 200 rows, sampled every third.
    const px = raster(220, 220, (x, y) => (x + 0.5 - 110) ^^ 2 + (y + 0.5 - 110) ^^ 2 <= 100.0 ^^ 2);
    const mean = makeWrapHull(px, 220, 220, 6, WrapHullMode.mean);
    const envelope = makeWrapHull(px, 220, 220, 6, WrapHullMode.envelope);
    assert(mean.length == envelope.length && mean.length >= 2 * 52 && mean.length <= 2 * 70);
    // The middle row reaches both sides; the envelope is never inside the mean.
    const mid = mean.length / 4;
    assert(abs(mean[mid].x) < 0.02 && abs(mean[$ - 1 - mid].x - 1) < 0.02);
    foreach (i; 0 .. mean.length / 2)
        assert(envelope[i].x <= mean[i].x);
    // The hull, placed and tested, holds the centre and not a corner.
    assert(isPointInPolygon(mean, 0.5, 0.5));
    assert(!isPointInPolygon(mean, 0.05, 0.05));
}

@("wrapGeometry.makeWrapHull.empty")
@safe pure nothrow
unittest
{
    const px = raster(8, 8, (x, y) => false);
    assert(makeWrapHull(px, 8, 8, 2, WrapHullMode.mean).length == 0);
}
