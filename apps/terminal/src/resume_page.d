/// A separate review for each saved command. Enter alone discards the offer.
module resume_page;

import chrome : button, column;
import page_kit : bodyRowsFor, finishPage, header, Page, PageServices, prose;
import resume : quoted, ResumePlan;
import settings : ButtonLabels;
import sparkles.input.events : KeyEvent, Key;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.style : Slot;
import sparkles.ui.widget : Builder, Widget, WidgetKind, WidgetTree;
import std.conv : text;
import surfaces : SurfaceContext;

final class ResumePage : Page
{
    private ResumePlan plan;
    private void delegate(bool) decide;
    private HitBlock actions;
    private bool finished;
    private bool armed;

    this(ResumePlan plan, void delegate(bool) decide) @safe
    {
        super(PageServices.init);
        this.plan = plan;
        this.decide = decide;
    }

    override WidgetTree buildPage(in SurfaceContext ctx, int cols, int rows,
        ref HitRegistry hits) @safe
    {
        actions = hits.block(HitKey("terminal.resume", plan.pane), 2);
        Builder b;
        SurfaceContext bar = ctx;
        if (bar.targetRows < 2)
            bar.targetRows = 2;
        uint[] top = [header(b, text("Resume program in pane ", plan.pane, "?"), bar, backHit)];
        uint[] items;
        // The entire review is printable ASCII after quoting. Use physical
        // cell rows: word wrapping can clip the end of a long path when the
        // label and the path together are wider than the viewport.
        void line(string s) @safe
        {
            import std.algorithm.comparison : min;

            const width = cols > 4 ? cols - 4 : 1;
            while (s.length)
            {
                const n = min(s.length, width);
                items ~= b.add(Widget(kind: WidgetKind.text, text: s[0 .. n], slot: Slot.code));
                s = s[n .. $];
            }
        }
        items ~= prose(b, "A program requested this launch. Review every argument before running it.");
        line("Environment: " ~ quoted(plan.context));
        line("Directory: " ~ (plan.cwd.length ? quoted(plan.cwd) : "session default"));
        foreach (i, arg; plan.argv)
            line(text("argv[", i, "] ", quoted(arg)));
        const content = column(b, items);
        uint[] bottom = [
            button(b, "", armed ? "Resume · Enter" : "Resume (r)", ButtonLabels.text,
                actions[1], primary: armed, minRows: ctx.targetRows),
            button(b, "", "Discard · normal restore", ButtonLabels.text, actions[0],
                minRows: ctx.targetRows)];
        viewRows = bodyRowsFor(b, top, bottom, cols, rows);
        return finishPage(b, top, content, bottom, viewRows, scrollBody, cols, rows);
    }

    private bool finish(bool launch) @system
    {
        if (!finished)
        {
            finished = true;
            decide(launch);
        }
        return true;
    }

    override bool onHit(size_t id) @system
    {
        size_t i;
        return actions.indexOf(id, i) && finish(i == 1);
    }

    override void cancel() @system { finish(false); }
    override bool confirm() @system => finish(armed);

    override bool onKey(in KeyEvent k) @system
    {
        // The overlay binding calls confirm after Page.key declines Enter.
        if (k.key == Key.enter)
            return false;
        armed = k.key == Key.char_ && k.ch == 'r';
        return armed;
    }
}

///
@("resume_page.longArgumentsAreVisibleInFull")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.array : replicate;

    ResumePlan plan;
    plan.argv = ["example", "word ".replicate(30) ~ "end"];
    auto page = new ResumePage(plan, null);
    HitRegistry hits;
    SurfaceContext ctx;
    ctx.area = typeof(ctx.area)(0, 0, 40, 20);
    auto tree = page.build(ctx, 40, hits);
    string data;
    foreach (ref node; tree.nodes)
        if (node.slot == Slot.code)
        {
            assert(node.text.length <= 36);
            data ~= node.text;
        }
    assert(data.canFind(`argv[1] ` ~ quoted(plan.argv[1])));
}

///
@("resume_page.explicitConsentOnly")
@system unittest
{
    bool launch;
    int calls;
    ResumePlan plan;
    plan.argv = ["echo", "", "a; b"];
    auto decide = (bool run) { ++calls; launch = run; };
    auto page = new ResumePage(plan, decide);
    assert(page.confirm() && calls == 1 && !launch);
    page.cancel();
    assert(calls == 1);
    page = new ResumePage(plan, decide);
    assert(page.key(KeyEvent(Key.char_, 'r')));
    assert(!page.key(KeyEvent(Key.enter)) && page.confirm() && launch);
}
