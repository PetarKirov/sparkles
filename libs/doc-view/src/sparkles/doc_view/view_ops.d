/**
The document's paint loop, shared by every GPU host (`UIA14`): which of the
viewer model's display-list operations a viewport shows, and the hover/drag
animation of the active in-document scrollbar applied to them.

hue's window and the embeddable pane ($(MREF sparkles,doc_view,pane)) both
emit through this, so the two cannot drift on culling or on how a fence's bar
lights up. Backend-free: operations in, operations out.
*/
module sparkles.doc_view.view_ops;

import sparkles.ui.canvas : DrawOp, match, OpKind, PopShift, PushShift, RuleEdge,
    Scrollbar;

import sparkles.doc_view.viewer_model : ViewerModel;

/**
Calls `sink` with each operation of `vm` that is visible with `vm.top` at the
top of a `docRows`-row viewport — clip brackets always, so they balance — in
paint order, the active bar's animation written into its copy. The operations
are in document cells; the caller places them.
*/
void emitVisibleOps(ref ViewerModel vm, long docRows, scope void delegate(ref DrawOp op) sink)
{
    // The rows the open shifts move their content by: a block scrolled
    // without a rebuild paints its lines away from where they were laid
    // out, so they are culled where they will land.
    float[16] shifts = 0;
    size_t depth;
    float moved = 0;
    foreach (ref sourceOp; vm.ops)
    {
        const oy = sourceOp.rect.y + moved;
        // Brackets carry no row of their own — a clip's, or a viewport's
        // sub-cell shift (`LAY7`) — and always pass, so they balance.
        if (sourceOp.kind != OpKind.pushClip
            && sourceOp.kind != OpKind.popClip
            && sourceOp.kind != OpKind.pushShift
            && sourceOp.kind != OpKind.popShift
            && (oy + sourceOp.rect.height <= vm.top
                || oy > vm.top + docRows))
            continue;
        auto op = sourceOp;
        // A block's keyed shift takes its scroll now: moving it does not
        // rebuild the document (`ViewerModel.paintShift`).
        op.payload.match!(
            (ref PushShift s)
            {
                if (s.key)
                    vm.paintShift(s);
                if (depth < shifts.length)
                    shifts[depth] = s.dy;
                ++depth;
                moved += s.dy;
            },
            (ref PopShift _)
            {
                if (depth)
                {
                    --depth;
                    if (depth < shifts.length)
                        moved -= shifts[depth];
                }
            },
            (ref Scrollbar b) { cast(void) presentBar(vm, b); }, (ref _) {});
        sink(op);
    }
}

/**
A code block's or a table's bar as this frame shows it (`SCV13`, `SCV14`):
where its block is scrolled to, the fraction past the whole cells included,
and — when it is the bar the pointer is over or holds — how far its hover
easing has run, its track lit and its thumb in the theme's hover colour,
or its pressed one while held (`scrollbar.thumb.hover`, `InteractionState`).
A bar the pointer has left is shown as built. True when the bar changed.
*/
bool presentBar(ref const ViewerModel vm, ref Scrollbar bar) @safe
{
    import sparkles.ui.style : InteractionState, resolveSlot, Slot, StateSet;

    const was = bar;
    vm.paintBar(bar);
    const activeSv = vm.activeBar();
    if (activeSv is null
        || (vm.activeFenceOwner == size_t.max && vm.activeTableOwner == size_t.max))
        return bar != was;
    const h = bar.edge == RuleEdge.centerY;
    const isFence = vm.activeFenceOwner != size_t.max;
    const want = isFence
        ? (h ? vm.hits.fenceHBar : vm.hits.fenceVBar)[vm.activeFenceOwner]
        : (h ? vm.hits.tableHBar : vm.hits.tableVBar)[vm.activeTableOwner];
    foreach (ref const t; vm.targets)
    {
        if (want == 0 || t.hitId != want || t.rect != bar.rect)
            continue;
        const s = h ? activeSv.h : activeSv.v;
        bar.expandPercent = barPercent(h ? activeSv.hAnim.percent : activeSv.vAnim.percent);
        bar.trackLit = s.hovered || s.dragging;
        if (bar.trackLit)
            bar.fg = resolveSlot(vm.palette, Slot.thumb, vm.pageFg, vm.pageBg,
                StateSet.of(s.dragging ? InteractionState.pressed : InteractionState.hover)).fg;
        break;
    }
    return bar != was;
}

/**
Writes this frame's presentation into `vm`'s own operations, for a host that
paints them as they are rather than through $(LREF emitVisibleOps) (hue's
panes): each block's keyed shift takes where its block is scrolled now, so a
code block or a table glides between cells without a rebuild (`LAY7`), and
each block bar its $(LREF presentBar) state. Idempotent: both are computed
from the model's state, never from what the operation held.
*/
void presentInPlace(ref ViewerModel vm) @safe
{
    foreach (ref op; vm.ops)
        op.payload.match!(
            (ref PushShift s) { if (s.key) vm.paintShift(s); },
            (ref Scrollbar b) { cast(void) presentBar(vm, b); },
            (ref _) {});
}

/// A scrollbar's expansion, as the whole percent a `Scrollbar` carries.
ubyte barPercent(float value) @safe pure nothrow @nogc
    => value <= 0 ? 0 : value >= 100 ? 100 : cast(ubyte) value;

@("view_ops.barPercent.clamps")
@safe pure nothrow @nogc unittest
{
    assert(barPercent(-3) == 0);
    assert(barPercent(42.7) == 42);
    assert(barPercent(250) == 100);
}

@("view_ops.emitVisibleOps.keepsAViewportsShiftAnywhereInTheDocument")
@system unittest
{
    import sparkles.ui.canvas : popClipOp, popShiftOp, pushClipOp, pushShiftOp,
        textRunOp;
    import sparkles.ui.geometry : Rect;

    // A code block scrolled half a line, far down the document: its shift
    // carries no row, and must reach the canvas wherever the view is (`LAY7`).
    ViewerModel vm;
    vm.ops = [pushClipOp(Rect(0, 40, 20, 4)), pushShiftOp(0, -0.5f),
        textRunOp(Rect(0, 41, 4, 1), "code"), popShiftOp(), popClipOp()];
    vm.top = 38;
    OpKind[] seen;
    emitVisibleOps(vm, 10, (ref DrawOp op) { seen ~= op.kind; });
    assert(seen == [OpKind.pushClip, OpKind.pushShift, OpKind.textRun,
        OpKind.popShift, OpKind.popClip]);
}
