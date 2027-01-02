/// Live program status, with a stable pane identity on every hit target.
module activity_page;

import sparkles.input.events : Key, KeyEvent;
import sparkles.ui.geometry : SizeSpec;
import sparkles.ui.hit_ids : HitKey, HitRegistry;
import sparkles.ui.style : Slot;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;

import activity : ActivityModel, ActivityRow;
import chrome : column, label;
import page_kit : bodyRowsFor, breakLong, finishPage, header, Page, PageServices, prose;
import surfaces : SurfaceContext;

/// Follow the highest priority task until the user moves the selection.
final class ActivityPage : Page
{
    private ActivityModel* live;
    private const(ActivityRow)[] shown;
    private size_t selected;
    private bool keyboard;
    private bool reveal;
    private size_t[] entries;

    this(ActivityModel* rows, PageServices services) @safe
    {
        super(services);
        live = rows;
    }

    override WidgetTree buildPage(in SurfaceContext ctx, int cols, int rows,
        ref HitRegistry hits) @safe
    {
        const next = live.rows;
        if (shown !is next)
        {
            const previous = selected;
            selected = 0;
            if (keyboard && previous < shown.length)
            {
                const task = shown[previous];
                keyboard = false;
                foreach (i, ref r; next)
                    if (r.pane == task.pane && r.task == task.task)
                    {
                        selected = i;
                        keyboard = true;
                        break;
                    }
                reveal = previous != selected;
            }
            shown = next;
            entries.length = shown.length;
        }
        Builder b;
        SurfaceContext bar = ctx;
        if (bar.targetRows < 2)
            bar.targetRows = 2;
        uint[] top = [header(b, "Activity", bar, backHit)];
        uint[] items;
        foreach (i, ref r; shown)
        {
            // A held press must not follow the row index into another pane.
            entries[i] = hits.block(HitKey("terminal.activity." ~ r.task, r.pane), 1).id;
            const text = (selected == i ? "▶ " : "  ") ~ r.label;
            items ~= b.add(Widget(kind: WidgetKind.column,
                children: [prose(b, breakLong(text, cols > 6 ? cols - 4 : 1))],
                width: SizeSpec.grow(),
                height: SizeSpec(SizeSpec.Kind.fit, 0, ctx.targetRows),
                hitId: entries[i], slot: selected == i ? Slot.selection : Slot.inherit,
                paintBackground: selected == i));
        }
        if (!items.length)
            items ~= label(b, "No programs reporting activity");
        const content = column(b, items);
        viewRows = bodyRowsFor(b, top, null, cols, rows);
        const target = reveal && shown.length ? items[selected] : uint.max;
        reveal = false;
        return finishPage(b, top, content, null, viewRows, scrollBody, cols, rows, target);
    }

    override bool confirm() @system =>
        selected < shown.length && services.focusPane !is null && services.focusPane(shown[selected].pane);

    override bool onHit(size_t id) @system
    {
        foreach (i, hit; entries)
            if (hit == id)
            {
                selected = i;
                return confirm();
            }
        return false;
    }

    override void scrolled(int delta) @safe
    {
        import std.algorithm.comparison : clamp;

        if (!shown.length)
            return;
        selected = cast(size_t) clamp(cast(long) selected + delta, 0L, cast(long) shown.length - 1);
        keyboard = true;
        reveal = true;
    }

    override bool onKey(in KeyEvent k) @system
    {
        if (!shown.length || k.key != Key.char_ || (k.ch != 'j' && k.ch != 'k'))
            return false;
        scrolled(k.ch == 'j' ? 1 : -1);
        return true;
    }
}

///
@("activity_page.highestPriorityFocusesOrigin")
@system unittest
{
    import sparkles.terminal_view.osc_query : OscScanner;
    import sparkles.terminal_view.protocols : ProtocolInbox, observeOsc;

    ActivityModel live;
    void report(uint pane, string state)
    {
        OscScanner sc;
        ProtocolInbox inbox;
        sc.payload ~= "7501;state=" ~ state;
        observeOsc(inbox, sc, -1);
        live.update(pane, inbox.statuses);
    }
    report(2, "working");
    report(3, "blocked");
    PageServices s;
    ulong focused;
    s.focusPane = (ulong id) { focused = id; return true; };
    auto p = new ActivityPage(&live, s);
    HitRegistry hits;
    SurfaceContext ctx;
    ctx.cellW = ctx.cellH = 1;
    ctx.area = typeof(ctx.area)(0, 0, 80, 24);
    p.build(ctx, 80, hits);
    assert(p.confirm() && focused == 3);
    const held = p.entries[0];
    assert(p.key(KeyEvent(Key.down)) && p.confirm() && focused == 2);
    report(3, "done");
    hits.beginFrame();
    p.build(ctx, 80, hits);
    assert(p.confirm() && focused == 2);
    assert(p.onHit(held) && focused == 3);
    assert(p.key(KeyEvent(Key.home)) && p.confirm() && focused == 2);
    assert(p.key(KeyEvent(Key.char_, 'j')) && p.confirm() && focused == 3);
    live.remove(3);
    hits.beginFrame();
    p.build(ctx, 80, hits);
    assert(!p.onHit(held));
    assert(p.confirm() && focused == 2);
    live.remove(2);
    p.build(ctx, 80, hits);
    assert(!p.confirm());
}
