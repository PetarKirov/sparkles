/**
The `splitter` page, as the q9-grid adapter builds it, in a window's cells:
each pane's paragraph wraps at spaces.
*/
module splitter;

import std.array : join;
import std.format : format;

import adapter : Proto;
import waist;

private enum para = "Layout decides what fits: this paragraph is clamped to three lines at the width it is "
    ~ "given, and the button below it appears only when the clamp actually hides something.";

/// Both panes' prose wraps at spaces: each pane's lines, joined by a space,
/// are the paragraph. (It wrapped anywhere, mid-word, the core's
/// `Wrap.chars` default, as the scroll page's prose did.)
@("viewer.splitter.proseWrapsAtSpaces")
@system unittest
{
    foreach (w; [85, 30])
    {
        Proto p;
        assert(p.open("splitter"));
        Scene scene;
        const tm = TextMeasure.init;
        foreach (f; 0 .. 2)
        {
            scene.clear();
            cast(void) p.frame(Surface(w, 31, Unit.cells), null, Clock(f * 16, 16, f), tm, scene);
        }
        string[][uint] lines;
        uint[] order;
        foreach (ref op; scene.ops)
            if (op.op == OpCode.text && op.node != uint.max)
            {
                if (op.node !in lines)
                    order ~= op.node;
                lines[op.node] ~= op.text.idup;
            }
        assert(order.length == 2, format("%s: %s panes of text", w, order.length));
        foreach (n; order)
        {
            assert(lines[n].length > 1, format("%s: %s", w, lines[n]));
            assert(lines[n].join(" ") == para, format("%s: %s", w, lines[n]));
        }
    }
}
