/**
UI-Q9, option **A**: a component reads interaction state only (hover, open,
pointer, scroll anchor, expanded) from the element store, never geometry.
Everything geometry-dependent is decided after layout, in the same frame, by
the library layouts below (`measure`/`arrange` over POD params), the overlay
solve, painters, or dispatch against the last painted frame.

The layouts are library code a widget set would ship; the core mechanisms
they lean on are marked `Q9:` in `uicore.d`.
*/
module q9_a;

import uicore;
import widgets_common : button;
import q9_model;

private int max(int a, int b) @safe pure nothrow @nogc => a > b ? a : b;
private int min(int a, int b) @safe pure nothrow @nogc => a < b ? a : b;
private int clamp(int v, int lo, int hi) @safe pure nothrow @nogc => v < lo ? lo : v > hi ? hi : v;

// ── 1. overflow toolbar ─────────────────────────────────────────────────────

/// Choose-by-fit: as many leading children as fit, then the last child (the
/// "»" button) when any is left out. Publishes how many it showed.
struct OverflowRow
{
    int gap = 1;

    static Size measure(in OverflowRow p, Constraints c, scope const(Child)[] kids) @safe pure nothrow @nogc
    {
        int w, h;
        foreach (i, ref k; kids[0 .. $ - 1])
        {
            w += k.fitW + (i ? p.gap : 0);
            h = max(h, k.fitH);
        }
        return Size(w, max(h, kids[$ - 1].fitH));
    }

    /// Q2:intrinsic: a choose-by-fit row can shrink to its "»" alone, so
    /// that is its min-content width (a grid's `auto`/`fr` floor); its
    /// max-content width is every item.
    static int intrinsic(in OverflowRow p, Intrinsic which, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        if (which == Intrinsic.minContent)
            return kids[$ - 1].fitW;
        int w;
        foreach (i, ref k; kids[0 .. $ - 1])
            w += k.fitW + (i ? p.gap : 0);
        return w;
    }

    static void arrange(in OverflowRow p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const n = cast(int) kids.length - 1;
        int all;
        foreach (i; 0 .. n)
            all += kids[i].fitW + (i ? p.gap : 0);
        int shown = n;
        if (all > inner.w)
        {
            const room = inner.w - kids[n].fitW - p.gap;
            int used;
            for (shown = 0; shown < n && used + (shown ? p.gap : 0) + kids[shown].fitW <= room; shown++)
                used += (shown ? p.gap : 0) + kids[shown].fitW;
        }
        int x;
        foreach (i; 0 .. n)
        {
            kids[i].hidden = i >= shown;
            kids[i].x = x;
            if (i < shown)
                x += kids[i].fitW + p.gap;
        }
        kids[n].hidden = shown == n;
        kids[n].x = x; // Round 3: beside the last item it shows (at the row's end, a wide row left it stranded)
        if (shown == n) // Round 1: a hidden "»" leaves its menu closed (it would reopen on a later narrowing)
            ctx.commitOpen(n, false);
        ctx.setResult(shown);
    }
}

/// The menu's rows: hides the rows the toolbar `source` showed (its
/// published count), so the menu lists exactly the overflow.
struct OverflowMenu
{
    ulong source;

    private static int from(in OverflowMenu p, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        const s = ctx.laidOut(p.source);
        return s.resultKnown ? s.result : 0; // Round 1: only a published result (not just a placed rect)
    }

    static Size measure(in OverflowMenu p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        int w, h;
        foreach (i, ref k; kids)
            if (i >= from(p, ctx))
            {
                w = max(w, k.fitW);
                h += k.fitH;
            }
        return Size(w, h);
    }

    static void arrange(in OverflowMenu p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const k0 = from(p, ctx);
        int y;
        foreach (i, ref k; kids)
        {
            k.hidden = i < k0;
            k.x = 0;
            k.y = y;
            k.w = inner.w;
            if (!k.hidden)
                y += k.h;
        }
    }
}

/// An overflow toolbar. The "»" button's open state is interaction state
/// (the element store); which items overflow is decided by layout.
Node overflowToolbar(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] items = null)
    @safe pure nothrow @nogc
    => toolbarAt(ui, ui.peekId, items);

private Node toolbarAt(ref Ui ui, ulong bar, scope const(Item)[] items) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(OverflowRow(gap: 1)),
        sem: Sem(role: Role.toolbar), children:
        items.toUi(ui).mapKeyed!(it => it.key, it => ui.button(label: it.label, onPress: ui.on(Q9Msg(PressItem(it.key))))),
        moreButton(ui, bar, items));

private Node moreButton(ref Ui ui, ulong bar, scope const(Item)[] items) @safe pure nothrow @nogc
    => moreButtonAt(ui, ui.peekState, bar, items);

private Node moreButtonAt(ref Ui ui, in ElemState s, ulong bar, scope const(Item)[] items) @safe pure nothrow @nogc
    => ui.box(layout: Lay(pad: Pad.xy(1, 0)), bg: Slot.surface,
        sem: Sem(role: Role.button, focusable: true), label: "»", onPress: ui.on(Q9Msg(ToggleMore())), children:
        ui.text(text: "»"),
        s.open
            ? ui.box(floating: Floating(active: true, overlay: true, attachX: Align.end), bg: Slot.surface,
                custom: ui.layout(OverflowMenu(bar)), sem: Sem(role: Role.menu), children:
                items.toUi(ui).mapKeyed!(it => it.key, it => ui.box(layout: Lay(pad: Pad.xy(1, 0)),
                    sem: Sem(role: Role.menuItem, merge: true), onPress: ui.on(Q9Msg(PressItem(it.key))),
                    children: ui.text(text: it.label))))
            : Node.none);

// ── 2. tooltip only when the label is truncated ─────────────────────────────

/// Shows its one child only when the element `target` was cut short.
struct ShowIfTruncated
{
    ulong target;

    static Size measure(in ShowIfTruncated p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const t = ctx.laidOut(p.target);
        return t.known && !t.truncated ? Size(0, 0) : Size(kids[0].fitW, kids[0].fitH);
    }

    static void arrange(in ShowIfTruncated p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        kids[0].hidden = !ctx.laidOut(p.target).truncated;
        kids[0].w = inner.w;
        if (kids[0].hidden) // Round 1: an overlay that shows nothing is not open (AUT47/AUT48)
            ctx.hideSelf();
    }
}

/// A one-line label, ellipsized when cut, with a tooltip while hovered —
/// but only when the label is in fact cut.
Node truncLabel(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null) @safe pure nothrow @nogc
    => truncLabelAt(ui, ui.peekId, ui.peekState, text);

private Node truncLabelAt(ref Ui ui, ulong id, in ElemState s, scope const(char)[] text) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), label: text, sem: Sem(role: Role.text), children:
        ui.text(text: text, wrap: Wrap.none),
        s.hover
            ? ui.box(floating: Floating(active: true, overlay: true),
                custom: ui.layout(ShowIfTruncated(Ui.childId(id, 0))), children:
                ui.box(layout: Lay(pad: Pad.xy(1, 0)), bg: Slot.surface, sem: Sem(role: Role.tooltip, merge: true),
                    children: ui.text(text: text)))
            : Node.none);

// ── 3. "Show more" only when the text exceeds N lines ──────────────────────

/// A text (child 0) clamped to `lines`, and a toggle (child 1) shown only
/// when the text at this width needs more.
struct ClampLines
{
    int lines;
    bool expanded;

    static Size measure(in ClampLines p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        if (!c.boundedW)
            return Size(max(kids[0].fitW, kids[1].fitW), kids[0].fitH);
        const h = ctx.heightFor(0, c.maxW);
        const over = h > p.lines;
        return Size(min(max(kids[0].fitW, kids[1].fitW), c.maxW),
            (over && !p.expanded ? p.lines : h) + (over ? kids[1].fitH : 0));
    }

    static void arrange(in ClampLines p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const h = ctx.heightFor(0, inner.w);
        const over = h > p.lines;
        kids[0].w = inner.w;
        kids[0].h = over && !p.expanded ? p.lines : h;
        kids[1].hidden = !over;
        kids[1].y = kids[0].h;
    }
}

/// A paragraph clamped to `lines`, with "Show more" when it needs more. The
/// expanded state is interaction state.
Node clampedText(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] text = null, int lines = 3,
    int index = 0) @safe pure nothrow @nogc
    => clampedTextAt(ui, ui.peekState, text, lines, index);

private Node clampedTextAt(ref Ui ui, in ElemState s, scope const(char)[] text, int lines, int index)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ClampLines(lines, s.open)), children:
        ui.text(text: text),
        ui.button(label: s.open ? "Show less" : "Show more", onPress: ui.on(Q9Msg(ToggleExpand(index)))));

// ── 4. container query ──────────────────────────────────────────────────────

/// Shows child 0 when the box is at least `fullAt` wide, else child 1 (a
/// container query: the width the parent gives, not the window's).
struct ChooseByWidth
{
    int fullAt;

    static Size measure(in ChooseByWidth p, Constraints c, scope const(Child)[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const i = c.boundedW && c.maxW >= p.fullAt ? 0 : 1;
        if (!c.boundedW)
            return Size(kids[0].fitW, kids[0].fitH);
        return Size(min(kids[i].fitW, c.maxW), ctx.heightFor(i, c.maxW));
    }

    static void arrange(in ChooseByWidth p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const pick = inner.w >= p.fullAt ? 0 : 1;
        foreach (i, ref k; kids)
        {
            k.hidden = i != pick;
            k.w = inner.w;
            k.h = i == pick ? ctx.heightFor(i, inner.w) : 0;
        }
    }
}

/// A panel with a full (title beside body) and a compact (title above body)
/// structure. Both are built; layout shows one.
Node responsivePanel(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(char)[] body = null) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ChooseByWidth(40)), children:
        ui.box(layout: Lay(dir: Dir.row, gap: 2, w: Sizing.grow), children:
            ui.text(text: title, slot: Slot.heading, w: Sizing.fixed(16), wrap: Wrap.none),
            ui.box(layout: Lay(w: Sizing.grow), children: ui.text(text: body))),
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
            ui.text(text: title, slot: Slot.heading, wrap: Wrap.none),
            ui.text(text: body)));

// ── 5. scrollbar only when content overflows ───────────────────────────────

/// Content (child 0) and a bar (child 1). The bar is decided once, at the
/// full width: overflow there means a bar, whatever the narrower width does.
/// Two measures at most, so the decision terminates (CSS's rule).
struct AutoScroll
{
    int scrollY;

    static void arrange(in AutoScroll p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const h0 = ctx.heightFor(0, inner.w);
        const bar = h0 > inner.h && inner.w > 1; // Round 1: a one-cell viewport has no room for a bar
        const cw = bar ? inner.w - 1 : inner.w;
        const ch = bar ? max(1, ctx.heightFor(0, cw)) : h0;
        const sy = clamp(p.scrollY, 0, max(0, ch - inner.h));
        kids[0].x = 0;
        kids[0].y = -sy;
        kids[0].w = cw;
        kids[0].h = ch;
        kids[1].hidden = !bar;
        kids[1].x = inner.w - 1;
        kids[1].w = 1;
        kids[1].h = bar ? clamp(cast(int) (cast(long) inner.h * inner.h / ch), 1, inner.h) : 0; // Round 1: wide, clamped
        kids[1].y = bar ? clamp(cast(int) (cast(long) sy * inner.h / ch), 0, inner.h - kids[1].h) : 0;
        if (sy != p.scrollY)
            ctx.commitScroll(sy);
    }
}

/// A scroll area whose bar appears only when its content overflows.
Node autoScroll(ref Ui ui, NamedOnly _ = NamedOnly.init, Sizing h = Sizing.grow,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] children...) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow, h: h), scroll: Scroll(y: true, layoutOffset: true),
        custom: ui.layout(AutoScroll(ui.peekState.scrollY)), sem: Sem(role: Role.scrollArea), children:
        ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children: children),
        ui.box(bg: Slot.thumb));

/// Height proportional to width (a video, an image): narrower is *shorter*,
/// the case where the scrollbar decision can oscillate.
struct Aspect
{
    int num = 16, den = 9;
    static Size measure(in Aspect p, Constraints c, scope const(Child)[] kids) @safe pure nothrow @nogc
        => Size(c.boundedW ? c.maxW : p.num, (c.boundedW ? c.maxW : p.num) * p.den / p.num);
    static void arrange(in Aspect p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc {}
}

Node aspectBox(ref Ui ui, int num = 16, int den = 9) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Aspect(num, den)), bg: Slot.surface);

// ── 6–8. virtual list: variable heights, reveal, anchoring ─────────────────

/// The index of the row keyed `key`, searched outward from `hint` (an
/// insertion above moves it by the number inserted); `hint` when absent.
int findKey(scope const(VRow)[] rows, ulong key, int hint) @safe pure nothrow @nogc
{
    const n = cast(int) rows.length;
    if (n == 0)
        return 0;
    hint = clamp(hint, 0, n - 1);
    if (key == 0)
        return hint;
    for (int d = 0; d < n; d++)
    {
        if (hint + d < n && hashOf(rows[hint + d].key) == key)
            return hint + d;
        if (hint - d >= 0 && hashOf(rows[hint - d].key) == key)
            return hint - d;
    }
    return hint;
}

/**
Rows `[first, first + built)` and, last, the bar. The scroll position is
(anchor row, offset into it) — interaction state, no geometry — so the
anchor row is placed first and the rest stack from it; this frame's
measurements go into the retained index, which only the bar and the host's
wheel conversion read. `reveal` (an index, or −1) is brought fully into view.
*/
struct VirtualRows
{
    int first, anchor, anchorOff, reveal, count, estimate;
    ulong anchorKey; // Round 1: the key the store holds (a deleted anchor must re-commit)

    static void arrange(in VirtualRows p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const built = cast(int) kids.length - 1;
        auto idx = ctx.heightIndex(p.count, p.estimate);
        const w = inner.w - 1;
        auto rel = ctx.ints(built + 1); // row tops, relative to the first built row
        foreach (i; 0 .. built)
        {
            kids[i].x = 0;
            kids[i].w = w;
            kids[i].h = ctx.heightFor(i, w);
            idx.set(p.first + i, kids[i].h);
            rel[i + 1] = rel[i] + kids[i].h;
        }
        const ai = p.anchor - p.first;
        // Round 1: an offset past the anchor row (it got shorter: a wider pane) clamps to the row
        int top = ai >= 0 && ai < built ? rel[ai] + clamp(p.anchorOff, 0, max(0, kids[ai].h - 1)) : 0;
        if (p.reveal >= 0)
        {
            const r = p.reveal - p.first;
            if (rel[r] < top)
                top = rel[r];
            else if (rel[r + 1] > top + inner.h)
                top = rel[r + 1] - inner.h;
        }
        if (p.first + built == p.count && rel[built] - top < inner.h)
            top = rel[built] - inner.h; // past the end: settle at the bottom
        if (top < 0 && p.first == 0)
            top = 0;
        int a = 0;
        foreach (i; 0 .. built)
        {
            kids[i].y = rel[i] - top;
            kids[i].hidden = rel[i + 1] <= top || rel[i] >= top + inner.h;
            if (rel[i + 1] <= top)
                a = i + 1;
        }
        if (a >= built)
            a = built - 1;
        if (built > 0)
        {
            if (a != ai || top - rel[a] != p.anchorOff || hashOf(ctx.keyOf(a)) != p.anchorKey)
                ctx.commitAnchor(hashOf(ctx.keyOf(a)), p.first + a, top - rel[a]);
            if (p.reveal >= 0)
                ctx.commitRevealed(ctx.keyOf(p.reveal - p.first));
        }
        // the bar, from the index: this frame's rows measured, the rest estimated
        const total = max(1, idx.total);
        const pos = idx.prefix(p.first + a) + (built > 0 ? top - rel[a] : 0);
        kids[built].x = inner.w - 1;
        kids[built].w = 1;
        kids[built].h = clamp(cast(int) (cast(long) inner.h * inner.h / total), 1, inner.h); // Round 1: 64-bit
        kids[built].y = clamp(cast(int) (cast(long) pos * inner.h / total), 0, inner.h - kids[built].h);
    }
}

/**
A virtual list over `rows` with variable-height (wrapping) rows. It builds
from the anchor row as many rows as could fill `surfaceH` at `minRowH` each
— a bound from the frame's input, not from layout — plus the newly selected
row when it lies outside that window.
*/
Node virtualRows(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(VRow)[] rows = null,
    int surfaceH = 0, ulong selected = 0, int minRowH = 1, int estimate = 2) @safe pure nothrow @nogc
{
    const s = ui.peekState;
    const n = cast(int) rows.length;
    const anchor = findKey(rows, s.anchorKey, s.anchorIdx);
    // Round 1: an empty list (a filter, a reload) with a stale selection reveals nothing
    const want = n > 0 && selected && hashOf(selected) != s.revealed ? findKey(rows, hashOf(selected), anchor) : -1;
    const reveal = want >= 0 && hashOf(rows[want].key) == hashOf(selected) ? want : -1;
    const cap = surfaceH / minRowH + 1;
    int first = anchor;
    int last = min(n, anchor + cap);
    if (reveal >= 0 && reveal < first)
    {
        first = reveal;
        last = min(n, reveal + cap);
    }
    else if (reveal >= last)
    {
        first = max(0, reveal - cap + 1);
        last = reveal + 1;
    }
    if (last == n)
        first = max(0, min(first, n - cap));
    return ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true, layoutOffset: true),
        custom: ui.layout(VirtualRows(first, anchor, s.anchorOff, reveal, n, estimate, s.anchorKey)),
        sem: Sem(role: Role.list), children:
        rows[first .. last].toUi(ui).mapKeyed!(r => r.key, r => listRow(ui, r.text, r.key == selected)),
        ui.box(bg: Slot.thumb));
}

Node listRow(ref Ui ui, scope const(char)[] text, bool selected) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), bg: selected ? Slot.accent : Slot.none,
        sem: Sem(role: Role.listItem, merge: true), children: ui.text(text: text));

/// The host's wheel: moves the anchor by `delta` cells against the last
/// painted frame's measurements (the index; estimates beyond it) — input
/// resolved against what the user saw (AUT7), not read by a component.
void wheel(ref Ui ui, ulong list, int delta) @safe pure nothrow @nogc
{
    ref s = ui.store.put(list);
    const idx = ui.peekIndex(list);
    int i = s.anchorIdx, off = s.anchorOff + delta;
    if (idx !is null && idx.count > 0) // Round 1: a prefix search, O(log n) whatever the delta
    {
        const pos = cast(long) idx.prefix(clamp(i, 0, idx.count)) + off;
        int into;
        i = idx.rowAt(cast(int) clamp(cast(int) (pos < 0 ? 0 : pos > int.max ? int.max : pos), 0, int.max), into);
        off = into;
    }
    s.anchorIdx = i;
    s.anchorOff = off < 0 ? 0 : off;
    s.anchorKey = 0; // the component re-keys from the index hint
}

// ── 9. sticky section headers ───────────────────────────────────────────────

/// Header, body, header, body … (each section a fragment). The header of the section at the viewport's top
/// sticks there, pushed up by the next header, and paints above the rows.
struct StickyColumn
{
    int scrollY;

    static void arrange(in StickyColumn p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        // Round 1: header s is child 2s, its body 2s + 1 (fragments keep reading order)
        const n = kids.length / 2;
        int y;
        foreach (s; 0 .. n)
        {
            const size_t[2] pair = [2 * s, 2 * s + 1];
            foreach (i; pair)
            {
                kids[i].x = 0;
                kids[i].w = inner.w;
                kids[i].h = ctx.heightFor(i, inner.w);
                kids[i].y = y;
                y += kids[i].h;
            }
        }
        const sy = clamp(p.scrollY, 0, max(0, y - inner.h));
        foreach (ref k; kids)
            k.y -= sy;
        foreach (s; 0 .. n)
        {
            ref h = kids[2 * s];
            const next = s + 1 < n ? kids[2 * s + 2].y : kids[2 * s + 1].y + kids[2 * s + 1].h; // where this section ends
            if (h.y >= 0 || next <= 0)
                continue;
            h.y = min(0, next - h.h);
            h.z = 1;
        }
        if (sy != p.scrollY)
            ctx.commitScroll(sy);
    }
}

Node stickySections(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Section)[] sections = null)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), scroll: Scroll(y: true, layoutOffset: true),
        custom: ui.layout(StickyColumn(ui.peekState.scrollY)), sem: Sem(role: Role.list), children:
        sections.toUi(ui).mapByIndex!(sec => ui.fragment(children:
            ui.box(layout: Lay(w: Sizing.grow), bg: Slot.surface,
                sem: Sem(role: Role.heading, merge: true), children: ui.text(text: sec.title)),
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
                sec.rows.toUi(ui).mapByIndex!(r => ui.text(text: r))))));

// ── 10. diagram edges and drag-reorder ──────────────────────────────────────

/// Paint-only edges: endpoints from both nodes' final rectangles.
struct EdgePainter
{
    ulong board;
    const(DEdge)[] edges;

    static void paint(in EdgePainter p, Rect r, ref DrawList list, scope ref const PaintCtx ctx)
        @safe pure nothrow @nogc
    {
        foreach (e; p.edges)
        {
            const a = ctx.rectOf(Ui.childIdKeyed(p.board, 1, hashOf(e.from)));
            const b = ctx.rectOf(Ui.childIdKeyed(p.board, 1, hashOf(e.to)));
            list.line(a.x + a.w, a.y + a.h / 2, b.x - 1, b.y + b.h / 2, Slot.border);
        }
    }
}

/// A board of nodes at model positions, joined by edges drawn after layout.
Node diagram(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(DNode)[] nodes = null,
    const(DEdge)[] edges = null) @safe pure nothrow @nogc
    => diagramAt(ui, ui.peekId, nodes, edges);

private Node diagramAt(ref Ui ui, ulong board, scope const(DNode)[] nodes, const(DEdge)[] edges)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.stack, w: Sizing.grow, h: Sizing.grow), sem: Sem(role: Role.diagram), children:
        ui.custom(paint: ui.painter(EdgePainter(board, edges))),
        nodes.toUi(ui).mapKeyed!(n => n.key, n => ui.box(layout: Lay(pad: Pad.xy(1, 0)), border: 1,
            floating: Floating(active: true, x: cast(short) n.x, y: cast(short) n.y),
            sem: Sem(role: Role.button, merge: true), children: ui.text(text: n.label))));

/// Items stacked, plus (last) a drop indicator at the gap nearest the
/// pointer while dragging. Publishes the drop index for the drop handler.
struct ReorderColumn
{
    int pointerY;
    bool dragging;

    static void arrange(in ReorderColumn p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx)
        @safe pure nothrow @nogc
    {
        const n = cast(int) kids.length - 1;
        const py = p.pointerY - ctx.laidOut(ctx.selfId).rect.y; // our own rect is final
        int y, drop = n;
        foreach (i, ref k; kids[0 .. n])
        {
            k.x = 0;
            k.y = y;
            k.w = inner.w;
            k.h = ctx.heightFor(i, inner.w);
            if (drop == n && py < y + (k.h + 1) / 2)
                drop = cast(int) i;
            y += k.h;
        }
        kids[n].hidden = !p.dragging;
        kids[n].x = 0;
        kids[n].w = inner.w;
        kids[n].h = 1;
        kids[n].y = drop < n ? kids[drop].y : y;
        kids[n].z = 1;
        ctx.setResult(drop);
    }
}

Node reorderList(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] items = null) @safe pure nothrow @nogc
    => reorderAt(ui, ui.peekState, items);

private Node reorderAt(ref Ui ui, in ElemState s, scope const(Item)[] items) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(ReorderColumn(s.pointerY, s.dragging)),
        sem: Sem(role: Role.list), children:
        items.toUi(ui).mapKeyed!(it => it.key, it => ui.box(layout: Lay(w: Sizing.grow),
            sem: Sem(role: Role.listItem, merge: true), children: ui.text(text: it.label))),
        ui.box(bg: Slot.accent));

// ── 11. a label column aligned across separate groups ──────────────────────

Node formField(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] label = null,
    scope const(char)[] value = null) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.row, gap: 1, w: Sizing.grow), children:
        ui.text(text: label, slot: Slot.dim, w: Sizing.group(1), wrap: Wrap.none),
        ui.text(text: value));

Node formGroup(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(Field)[] fields = null) @safe pure nothrow @nogc
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, pad: Pad.all(1)), border: 1, children:
        ui.text(text: title, slot: Slot.heading),
        fields.toUi(ui).mapByIndex!(f => ui.formField(label: f.label, value: f.value)));

// ── 12. splitter ────────────────────────────────────────────────────────────

struct Split
{
    int fraction; // ×10 000 of the width left of the handle

    static int leftOf(int fraction, int w) @safe pure nothrow @nogc => divRound((w - 1) * fraction, 10_000);

    static void arrange(in Split p, Size inner, scope Child[] kids, scope ref LayoutCtx ctx) @safe pure nothrow @nogc
    {
        const l = leftOf(p.fraction, inner.w);
        kids[0] = Child(kids[0].fitW, kids[0].fitH, kids[0].data, 0, 0, l, inner.h);
        kids[1] = Child(kids[1].fitW, kids[1].fitH, kids[1].data, l, 0, 1, inner.h);
        kids[2] = Child(kids[2].fitW, kids[2].fitH, kids[2].data, l + 1, 0, inner.w - l - 1, inner.h);
    }
}

/// The drag handler: the pointer against the container the user saw.
Q9Msg splitAt(PointerEvent e) @safe pure nothrow @nogc
    => Q9Msg(SetSplit(e.parent.w > 1 ? clamp(divRound((e.x - e.parent.x) * 10_000, e.parent.w - 1), 0, 10_000) : 0));

Node splitter(ref Ui ui, NamedOnly _ = NamedOnly.init, int fraction = 5000,
    NamedOnly _children = NamedOnly.init, scope ChildFn[] panes...) @safe pure nothrow @nogc
    => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), custom: ui.layout(Split(fraction)), children:
        panes[0](),
        ui.box(bg: Slot.border, sem: Sem(role: Role.separator), onPress: ui.on!splitAt),
        panes[1]());

// ── 13–14. FLIP and exit animation ──────────────────────────────────────────

/// A card that animates when it moves (even to another parent: `animKey`
/// survives a reparent) and fades out where it was when it unmounts.
Node animatedCard(ref Ui ui, NamedOnly _ = NamedOnly.init, ulong key = 0, scope const(char)[] label = null)
    @safe pure nothrow @nogc
    => ui.box(layout: Lay(pad: Pad.xy(1, 0), w: Sizing.grow), bg: Slot.surface, animKey: key + 1, animExit: true,
        sem: Sem(role: Role.button, merge: true), children: ui.text(text: label));
