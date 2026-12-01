/**
Round 2: the layout bugs the proto-viewer showed (`../proto-viewer/README.md`,
"What the screenshots show"), each as a test, on the viewer's own page data:

100 1 17 20 59 62 67 100 131 979 982 983 985 986 987 988 990 996LIST
    $(LI `dashboard-px-360` overflowed: its three columns' fixed minimums (a 160 px
        nav, 200 px KPI tracks) exceed 360 px. The dashboard now stacks its areas
        in one column below `dashNarrow`.)
    $(LI `forms-px-360`: the subgrid form's values ran past their fieldsets: the
        value track was `1fr`, whose automatic minimum is its longest value. It is
        `minmax(0, 1fr)` now, and the values wrap in what the labels leave.)
)
*/
module review_viewer;

import std.format : format;

import uicore;
import fluid;
import grid;
import q9_model;
import q2_pages;
import q2_tests : step, termT, guiT;

private static immutable string[6] nav = ["Overview", "Incidents", "Deployments", "Settings", "Billing", "Team"];
private static immutable string[4] events = ["Deploy 431 finished", "Alert cleared on api-7",
    "New user signups spiked", "Backup completed in 4 min"];
private static immutable Item[8] tools = [Item(1, "Copy"), Item(2, "Paste"), Item(3, "Cut"), Item(4, "Undo"),
    Item(5, "Redo"), Item(6, "Find"), Item(7, "Replace"), Item(8, "Share")];
private static immutable Field[12] kpis = () {
    Field[12] r;
    static immutable string[6] v = ["1.2 M", "34 k", "0.1 %", "220 ms", "99.98 %", "17"];
    static immutable string[6] l = ["Revenue", "Users", "Errors", "Latency p99", "Uptime", "Open incidents"];
    foreach (i; 0 .. 12)
        r[i] = Field(l[i % 6], v[i % 6]);
    return r;
}();
private static immutable Field[4] f1 = [Field("Name", "Ada Lovelace"), Field("Email address", "ada@example.org"),
    Field("Occupation", "Mathematician and writer"), Field("Born", "10 December 1815")];
private static immutable Field[3] f2 = [Field("Language", "English"), Field("Time zone", "Europe/London"),
    Field("Notification frequency", "Daily digest")];
private static immutable Field[2] f3 = [Field("Two-factor authentication", "Enabled"),
    Field("Active sessions", "3 devices")];
private static immutable FieldSet[3] formSets = [FieldSet("Account", f1), FieldSet("Preferences", f2),
    FieldSet("Security", f3)];

/// Every shown node of the frame lies within `[0, w)` horizontally.
private string[] overflowing(ref const Ui ui, int w) @safe
{
    string[] bad;
    foreach (i; 0 .. cast(uint) ui.nodeCount)
    {
        const n = Node(i);
        if (!ui.shown(n))
            continue;
        const r = ui.rectOf(n);
        if (r.x < 0 || r.x + r.w > w)
            bad ~= format("node %s (%s) at x %s w %s", i, ui[n].kind, r.x, r.w);
    }
    return bad;
}

@("review.viewer.dashboard.fitsAt360") @safe
unittest
{
    foreach (w; [360, 480, 639])
    {
        auto ui = new Ui;
        step(ui, w, 900, Backend.gui, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
            u.dashboard(tools: tools, nav: nav, kpis: kpis[], events: events)));
        const bad = overflowing(*ui, w);
        assert(bad.length == 0, format("dashboard at %s px overflows:\n  %-(%s\n  %)", w, bad));
    }
    // wide, the three-column template is unchanged (`q2.dashboard.frameOne.areas` checks it at 1280)
    auto ui = new Ui;
    step(ui, 768, 900, Backend.gui, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), children:
        u.dashboard(tools: tools, nav: nav, kpis: kpis[], events: events)));
    assert(overflowing(*ui, 768).length == 0);
}

@("review.viewer.forms.valuesInsideFieldsets") @safe
unittest
{
    foreach (w; [360, 480, 768])
    {
        auto ui = new Ui;
        step(ui, w, 900, Backend.gui, (ref Ui u) => u.box(layout: Lay(w: Sizing.grow), children:
            u.subgridForm(sets: formSets[])));
        string[] bad = overflowing(*ui, w);
        // each value box (a text's parent with the sunken background) stays inside its fieldset's content box
        foreach (i; 0 .. cast(uint) ui.nodeCount)
        {
            const n = Node(i);
            if ((*ui)[n].kind != Kind.text || (*ui)[n].parent == uint.max)
                continue;
            const box = Node((*ui)[n].parent);
            if ((*ui)[box].parent == uint.max)
                continue;
            const fs = Node((*ui)[box].parent);
            const b = ui.rectOf(box), f = ui.rectOf(fs), t = ui.rectOf(n);
            const fr = (*ui)[fs];
            const innerR = f.x + f.w - fr.pad.r - fr.border;
            if ((*ui)[box].slot == Slot.sunken && b.x + b.w > innerR)
                bad ~= format("%s px: value box at %s..%s past its fieldset's %s", w, b.x, b.x + b.w, innerR);
            if ((*ui)[box].slot == Slot.sunken && t.x + t.w > b.x + b.w)
                bad ~= format("%s px: value text %s..%s past its box's %s", w, t.x, t.x + t.w, b.x + b.w);
        }
        assert(bad.length == 0, format("forms:\n  %-(%s\n  %)", bad));
    }
}

/// Round 2: the utopia.fyi demo page: every width from 210 to 767 lays out inside the demo
/// viewport (no overflow), with space shown and hidden alike (the tints only paint).
@("review.viewer.utopia.fitsAndIsAFunctionOfWidth") @safe
unittest
{
    import utopia_page : utopiaDemo;
    foreach (w; [210, 360, 500, 686, 767])
    {
        ulong[2] h;
        foreach (show; [false, true])
        {
            auto ui = new Ui;
            step(ui, w, 2000, Backend.gui, (ref Ui u) => u.utopiaDemo(w, show));
            const bad = overflowing(*ui, w);
            assert(bad.length == 0, format("utopia at %s overflows:\n  %-(%s\n  %)", w, bad));
            assert(ui.agreementViolations.length == 0, format("%s", ui.agreementViolations));
            h[show] = ui.rectOf(Node(0)).h;
        }
        assert(h[0] == h[1], "show space only paints");
    }
}
