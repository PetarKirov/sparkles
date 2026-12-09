/**
The `scroll` page, as the q9-grid adapter builds it, in a window's cells:
the scroll area is the window, its bar at the window's right edge, and the
wheel reaches the end of its content.
*/
module scroll;

import std.format : format;

import sparkles.input : Event, Point, WheelEvent;

import adapter : Proto;
import waist;

private enum Rgba thumb = 0x80859cff; // the adapter's Slot.thumb

// Frames of the scroll page at `w` x `h` cells: the last frame's scene.
private Scene frames(ref Proto p, int w, int h, int n, scope const(Event)[] evs = null)
{
    Scene scene;
    const tm = TextMeasure.init;
    foreach (f; 0 .. n)
    {
        scene.clear();
        cast(void) p.frame(Surface(w, h, Unit.cells), f == 0 ? evs : null, Clock(f * 16, 16, f), tm, scene);
    }
    return scene;
}

private const(SceneOp)[] fillsOf(ref Scene scene, Rgba colour)
{
    const(SceneOp)[] r;
    foreach (ref op; scene.ops)
        if (op.op == OpCode.fill && op.rgba == colour && op.w > 0 && op.h > 0)
            r ~= op;
    return r;
}

/// The page is laid out at the window's size: its text uses the width and
/// re-wraps when the window narrows, and the bar sits at the window's right
/// edge. (It was a fixed 40 x 12 cells: text wrapped at 39 columns in an
/// 85-column window, ran past the edge of a 30-column one, and the bar,
/// at column 39, was beside the text or off the window.)
@("viewer.scroll.fillsTheWindow")
@system unittest
{
    foreach (w; [85, 60, 30])
    {
        Proto p;
        assert(p.open("scroll"));
        auto scene = frames(p, w, 31, 2);
        const bars = fillsOf(scene, thumb);
        assert(bars.length == 1, format("%s: %s thumbs", w, bars.length));
        assert(bars[0].x == w - 1 && bars[0].y == 0 && bars[0].h >= 1 && bars[0].h < 31,
            format("%s: the thumb is at %s", w, bars[0]));
        int right;
        foreach (ref op; scene.ops)
            if (op.op == OpCode.text && op.y >= 0 && op.y < 31)
            {
                const end = op.x + cast(int) codePoints(op.text);
                assert(op.x >= 0 && end <= w - 1, format("%s: \"%s\" at %s ends at %s", w, op.text, op.x, end));
                right = end > right ? end : right;
            }
        assert(right > w - 1 - 12, format("%s: the text wraps at %s, short of the width", w, right));
        // the area is the window's height: its content (the 16:9 box last) runs past the bottom
        const boxes = fillsOf(scene, 0x2a2e3eff);
        assert(boxes.length == 1 && boxes[0].y < 31 && boxes[0].y + boxes[0].h > 31,
            format("%s: the 16:9 box is at %s", w, boxes));
    }
}

/// The wheel scrolls the area to its end: the thumb reaches the bottom of
/// the window (to the cell), and the content's last box (the 16:9 one) ends there too.
@("viewer.scroll.wheelReachesTheEnd")
@system unittest
{
    Proto p;
    assert(p.open("scroll"));
    cast(void) frames(p, 60, 31, 2);
    Event[] down;
    foreach (_; 0 .. 40)
        down ~= Event(WheelEvent(dy: 1, pos: Point(5, 5)));
    auto scene = frames(p, 60, 31, 2, down);
    const bars = fillsOf(scene, thumb);
    // the core places the thumb at scrollY * h / contentH, rounded down: a cell short at most
    assert(bars.length == 1 && bars[0].y + bars[0].h >= 30, format("the thumb is at %s", bars));
    const boxes = fillsOf(scene, 0x2a2e3eff); // the 16:9 box, Slot.surface
    assert(boxes.length == 1 && boxes[0].y + boxes[0].h == 31, format("the 16:9 box is at %s", boxes));
}

/// The page's prose wraps at spaces, with a gap between paragraphs, and says
/// what the page shows. (It wrapped anywhere — "paragrap" / "h" — the core's
/// `Wrap.chars` default; its three copies of the popups page's paragraph ran
/// together, and that paragraph promised a line clamp and a "Show more"
/// button, which live on the popups page.)
@("viewer.scroll.proseWrapsAtSpaces")
@system unittest
{
    import std.algorithm : canFind;
    import std.array : join;
    import adapter : scrollParas;

    foreach (w; [85, 30])
    {
        Proto p;
        assert(p.open("scroll"));
        auto scene = frames(p, w, 60, 2);
        string[][uint] lines;
        Box[uint] boxes;
        uint[] order;
        foreach (ref op; scene.ops)
            if (op.op == OpCode.text && op.node != uint.max)
            {
                if (op.node !in lines)
                    order ~= op.node;
                lines[op.node] ~= op.text.idup;
            }
            else if (op.op == OpCode.tag)
                boxes[op.node] = Box(op.x, op.y, op.w, op.h);
        assert(order.length == scrollParas.length, format("%s: %s paragraphs", w, order.length));
        foreach (i, n; order)
        {
            assert(lines[n].join(" ") == scrollParas[i], format("%s: %s", w, lines[n]));
            assert(!scrollParas[i].canFind("clamp"));
            if (i)
            {
                const a = boxes[order[i - 1]], b = boxes[n];
                assert(b.y >= a.y + a.h + 1, format("%s: no gap between %s and %s", w, a, b));
            }
        }
    }
}
