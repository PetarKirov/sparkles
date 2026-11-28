/**
The viewer's tests: that what a prototype measures is what the canvas draws,
and that every page lowers to a scene whose text stays in its boxes.

`viewer.agreement.*` draws on a real Vulkan device (lavapipe will do) and so
is opt-in like the canvas's own readbacks: `SPARKLES_VULKAN_READBACK=1`.
*/
module agreement;

import std.format : format;
import std.math : abs;

import sparkles.test_runner.skip : skipTest;

import waist;
import viewer : CanvasMeasure, DrawnText, drawTextOp;
import adapter : Proto;

// The q9-grid pages the agreement is checked on, and the widths.
private static immutable string[] pxPages = ["dashboard", "cards", "subgrid-cards", "forms", "toolbar-grid"];
private static immutable int[] widths = [360, 768, 1280];

// A stand-in proportional font (no GPU): advances vary by letter.
private int fakeAdvance(const(void)*, scope const(char)[] run, int size64) @safe pure nothrow @nogc
{
    int w;
    for (size_t i; i < run.length; i = nextCodePoint(run, i))
        w += run[i] == ' ' ? 18 : run[i] == 'i' || run[i] == 'l' ? 14 : run[i] >= 'A' && run[i] <= 'Z' ? 40 : 32;
    return w * size64 / 64;
}

/// Every page, in both units, at three widths: each text line lies inside
/// its node's box (layout measured it with the breaker the lowering used).
@("viewer.scene.textStaysInItsBox")
@system unittest
{
    const tm = TextMeasure(null, &fakeAdvance, null);
    foreach (page; Proto.pages)
        foreach (unit; [Unit.px, Unit.cells])
            foreach (w; widths)
            {
                Proto p;
                assert(p.open(page.name));
                Scene scene;
                const s = Surface(unit == Unit.px ? w : w / 8, unit == Unit.px ? 900 : 60, unit);
                // two frames: the second sees the first's interaction state
                foreach (f; 0 .. 2)
                {
                    scene.clear();
                    cast(void) p.frame(s, null, Clock(f * 16, 16, f), tm, scene);
                }
                Box[uint] boxes;
                foreach (ref op; scene.ops)
                    if (op.op == OpCode.tag)
                        boxes[op.node] = Box(op.x, op.y, op.w, op.h);
                foreach (ref op; scene.ops)
                {
                    if (op.op != OpCode.text || op.node == uint.max || op.ellipsis)
                        continue;
                    const b = op.node in boxes;
                    if (b is null)
                        continue;
                    const wid = unit == Unit.px ? ceil64(lineWidth64(tm, op.text, op.size64))
                        : cast(int) codePoints(op.text);
                    assert(op.x >= b.x && op.x + wid <= b.x + b.w + (unit == Unit.px ? 0 : 0),
                        format("%s %s %s: \"%s\" is %s wide at %s, its box %s", page.name, unit, w, op.text,
                            wid, op.x, *b));
                }
            }
}

/**
The waist's point: on the canvas, each text line's ink ends where the
prototype measured it to end. The pages are laid out with the canvas's
measurement (the interface face at each exact em), drawn with the viewer's
own text lowering, read back, and every line's ink is checked against its
measured extent: no ink past it (beyond a glyph's overhang), and ink reaching
it.
*/
@("viewer.agreement.measuredIsDrawn")
@system unittest
{
    import std.file : read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.base.term_color : RgbColor;
    import sparkles.ui_vulkan.painter : FrameMetrics, TextMetrics;
    import sparkles.ui_vulkan.testing : Canvas, readbackEnabled, readbackSkipReason, Rig;

    if (!readbackEnabled)
        return skipTest(readbackSkipReason);
    const dir = environment.get("SPARKLES_FONTS_PATH");
    assert(dir !is null, "SPARKLES_FONTS_PATH is unset: run inside `nix develop`");
    const mono = cast(const(ubyte)[]) read(dir.buildPath("DejaVuSansMono.ttf"));
    const sans = cast(const(ubyte)[]) read(dir.buildPath("NotoSans.ttf"));
    enum W = 1280, H = 1400;
    auto rig = new Rig;
    rig.open("proto-viewer-agreement", W, H);
    scope (success)
        rig.close();
    assert(rig.canvas.cellFont(mono, 16, TextMetrics(ascent: 14)));
    const int[4] steps = [20, 17, 18, 24];
    assert(rig.canvas.interfaceFont(sans, null, steps));
    auto cm = CanvasMeasure!Canvas(&rig.canvas);
    const tm = cm.measure();

    size_t lines, checked;
    double worstOver = 0, worstShort = 0;
    foreach (page; pxPages)
        foreach (w; widths)
        {
            Proto p;
            assert(p.open(page));
            Scene scene;
            const s = Surface(w, H, Unit.px);
            foreach (f; 0 .. 2)
            {
                scene.clear();
                cast(void) p.frame(s, null, Clock(0, 0, f), tm, scene);
            }
            DrawnText[] drawn;
            const(SceneOp)[] texts;
            Box[uint] boxes;
            foreach (ref op; scene.ops)
                if (op.op == OpCode.tag)
                    boxes[op.node] = Box(op.x, op.y, op.w, op.h);
            const frame = rig.draw((ref Canvas c) {
                foreach (ref op; scene.ops)
                    if (op.op == OpCode.text && op.size64 > 0 && !op.ellipsis)
                    {
                        texts ~= op;
                        drawn ~= drawTextOp(&c, tm, op);
                    }
            }, FrameMetrics(cellW: 10, cellH: 20), RgbColor(0, 0, 0));
            foreach (i, ref op; texts)
            {
                lines++;
                const d = drawn[i];
                assert(d.right >= 0, "drawn in the interface face");
                assert(abs(d.right - d.measured) < 1,
                    format("%s at %s: \"%s\" advanced %.2f, measured %.2f", page, w, op.text, d.right, d.measured));
                // the ink, across the line box's height
                // the x-height band: inside this line, clear of its neighbours' ascenders and descenders
                const lineTop = op.y + op.baseline64 / 64 - op.size64 / 64 / 2, lineBottom = op.y + op.baseline64 / 64;
                // scanned to a pixel past the node's box: its neighbours' ink is beyond that
                const box = op.node in boxes;
                const scanTo = box is null ? cast(int) d.measured + 2 : box.x + box.w + 1;
                int inkRight = -1;
                foreach (y; lineTop < 0 ? 0 : lineTop .. lineBottom < H ? lineBottom : H)
                    foreach (x; op.x .. (scanTo < W ? scanTo : W))
                        if (frame[(y * W + x) * 4] > 40 && x + 1 > inkRight)
                            inkRight = x + 1;
                if (inkRight < 0 || op.text.length == 0)
                    continue;
                checked++;
                const over = inkRight - d.measured, short_ = d.measured - inkRight;
                worstOver = over > worstOver ? over : worstOver;
                worstShort = short_ > worstShort ? short_ : worstShort;
                // a glyph's ink may overhang its advance by a pixel or two (italics
                // none here); a last glyph's right bearing leaves ink short of it
                assert(over <= 1.5 && short_ <= op.size64 / 64 / 3 + 2,
                    format("%s at %s: \"%s\" ink ends at %s, measured %.2f", page, w, op.text, inkRight, d.measured));
            }
        }
    assert(checked > 100, format("only %s of %s lines checked", checked, lines));
    import std.stdio : stderr;
    stderr.writefln("agreement: %s lines, %s inked; ink past the measured end at most %.2f px, short of it at most %.2f px",
        lines, checked, worstOver, worstShort);
}
