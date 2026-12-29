/// Live program status, with a stable pane identity on every hit target.
module activity_page;

import chrome : column, label;
import page_kit : bodyRowsFor, breakLong, finishPage, header, hitBlock, Page, PageServices, prose;
import sparkles.input.events : Key, KeyEvent;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.geometry : SizeSpec;
import sparkles.ui.style : Slot;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
import surfaces : SurfaceContext;

struct ActivityRow
{
    uint pane;
    string label;
    int rank;
}

final class ActivityPage : Page
{
    private ActivityRow[][uint]* live;
    private ActivityRow[] shown;
    private size_t selected;
    private bool reveal;
    private HitBlock entries;
    private enum HitKey keyId = HitKey("terminal.activity.entries");

    this(ActivityRow[][uint]* rows, PageServices services) @safe
    {
        super(services);
        live = rows;
    }

    override WidgetTree buildPage(in SurfaceContext ctx, int cols, int rows,
        ref HitRegistry hits) @safe
    {
        import std.algorithm.sorting : sort;

        shown = null;
        foreach (group; *live)
            shown ~= group;
        shown.sort!((a, b) => a.rank != b.rank ? a.rank > b.rank : a.label < b.label);
        if (selected >= shown.length)
            selected = 0;
        entries = hitBlock(hits, keyId, shown.length);
        Builder b;
        SurfaceContext bar = ctx;
        if (bar.targetRows < 2)
            bar.targetRows = 2;
        uint[] top = [header(b, "Activity", bar, backHit)];
        uint[] items;
        foreach (i, ref r; shown)
        {
            const text = (selected == i ? "▶ " : "  ") ~ r.label;
            items ~= b.add(Widget(kind: WidgetKind.column,
                children: [prose(b, breakLong(text, cols > 6 ? cols - 4 : 1))],
                width: SizeSpec.grow(),
                height: SizeSpec(SizeSpec.Kind.fit, 0, ctx.targetRows),
                hitId: entries[i], slot: selected == i ? Slot.chromeAccent : Slot.inherit,
                paintBackground: selected == i));
        }
        if (!items.length)
            items ~= label(b, "No programs reporting activity");
        const content = column(b, items);
        viewRows = bodyRowsFor(b, top, null, cols, rows);
        const target = reveal ? items[selected] : uint.max;
        reveal = false;
        return finishPage(b, top, content, null, viewRows, scrollBody, cols, rows, target);
    }

    override bool confirm() @system =>
        selected < shown.length && services.focusPane !is null && services.focusPane(shown[selected].pane);

    override bool onHit(size_t id) @system
    {
        size_t i;
        if (!entries.indexOf(id, i))
            return false;
        selected = i;
        return confirm();
    }

    override bool onKey(in KeyEvent k) @system
    {
        if (!shown.length || k.key != Key.char_ || (k.ch != 'j' && k.ch != 'k'))
            return false;
        if (k.ch == 'j' && selected + 1 < shown.length)
            ++selected;
        else if (k.ch == 'k' && selected)
            --selected;
        reveal = true;
        return true;
    }
}

///
@("activity_page.highestPriorityFocusesOrigin")
@system unittest
{
    ActivityRow[][uint] live;
    live[2] = [ActivityRow(2, "working", 2)];
    live[3] = [ActivityRow(3, "blocked", 4)];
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
    assert(p.onKey(KeyEvent(Key.char_, 'j')) && p.confirm() && focused == 2);
}
