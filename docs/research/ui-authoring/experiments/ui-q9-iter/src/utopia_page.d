/**
Round 2: the demo at the top of https://utopia.fyi/ (its `<div class="demo">`),
rebuilt on the engine's own fluid lengths: a pure function of the demo's
viewport width, with no per-width numbers. Our own text (similar lengths,
the same number of steps and links) and a plain circle for the logo.

The CSS values, from the page's `.demo-root` (`--fluid-min-width: 210`,
`--fluid-max-width: 686`, 1rem = 16 px, linear and unclamped in
`--fluid-screen`):

$(LIST
    $(LI type: `--step--1` 9.75 → 12.5, `--step-0` 12.5 → 15, `--step-1` 15 → 20, `--step-5` 31 → 48;)
    $(LI space: s 12.5 → 15 (`--fc-s-*` from `--f-0-*`), 2xs ×0.5, xs ×0.75, m ×1.5,
        l ×2; pairs xs-s 9.375 → 15, s-m 12.5 → 22.5, m-l 18.75 → 30, s-l 12.5 → 30;)
    $(LI radii 25 → 0;)
    $(LI `.demo-wrap`: `max-width: 686px`, side and bottom borders s-l; every child after the
        first a top border m-l;)
    $(LI `.demo-header`: flex row, space-between, top border m-l, bottom border s-l, `--step--1`;
        the logo `--space-l` square; links `flex-end`, `li+li` a left border xs-s;)
    $(LI `h1` `--step-5`, line-height 1.05; `h1+p` `--step-1`;)
    $(LI `.demo-steps`: grid, `repeat(auto-fit, minmax(150px, 1fr))`, gap s-l; each step a border
        s, its `::before` counter a block with a bottom border 2xs; its `::after` a margin
        overlay (here: painted bands);)
    $(LI "Show space": margin borders rgba(228, 154, 44), padding borders rgba(169, 67, 154).)
)

Borders used as spacing are padding here; with `showSpace` the boxes whose
padding stands for a margin border are tinted `Slot.spaceMargin`, those for a
padding border `Slot.spacePadding`, and their content is a box on the demo's
own background, so the bands show.
*/
module utopia_page;

import uicore;
import fluid;
import grid;
import std.range : iota;

/// A length linear in the demo's viewport (the query container's width), `a` px at 210, `b` at 686.
Len demoLen(double a, double b) @safe pure nothrow @nogc
    => Len.linear64(toLu(a), toLu(b), 210, 686, Basis.container);

@safe pure nothrow @nogc
{
    Len stepM1() => demoLen(9.75, 12.5);
    Len step0() => demoLen(12.5, 15);
    Len step1() => demoLen(15, 20);
    Len step5() => demoLen(31, 48);
    Len sp2xs() => demoLen(6.25, 7.5);
    Len spS() => demoLen(12.5, 15);
    Len spL() => demoLen(25, 30);
    Len spXsS() => demoLen(9.375, 15);
    Len spML() => demoLen(18.75, 30);
    Len spSL() => demoLen(12.5, 30);
}

private static immutable Track[1] stepCols = [minmax(fnPx(150), fnFr())];

/// The steps' grid: as many 150-px-or-wider columns as fit, a fluid gap.
Grid demoSteps() @safe pure nothrow @nogc
    => Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, stepCols), colGap: spSL(), rowGap: spSL());

/// A plain circle, painted (the logo).
struct Circle
{
    static void paint(in Circle p, Rect r, ref DrawList list) @safe pure nothrow @nogc
    {
        const d = r.w < r.h ? r.w : r.h;
        const c2 = d; // twice the radius
        foreach (y; 0 .. d)
        {
            // half-width of the row at its centre: sqrt(r² − (y + ½ − r)²), integer
            const dy2 = (2 * y + 1 - c2) * (2 * y + 1 - c2);
            int hw;
            while ((2 * (hw + 1)) * (2 * (hw + 1)) + dy2 <= c2 * c2)
                hw++;
            if (hw)
                list.rect(Rect(r.x + d / 2 - hw, r.y + y, 2 * hw, 1), Slot.accent);
        }
    }
}

/// Our copy (Utopia's own is not copied): lengths like the original's.
static immutable string demoTitle = "Grow type and space smoothly without breakpoints";
static immutable string demoBody = "Rather than stacking up breakpoints to control every width, we can relax and let "
    ~ "the layout flow, using a steady and systematic approach to our type and spacing";
static immutable string[3] demoStepText = ["Pick type and space scales for a small screen",
    "Pick type and space scales for a large screen",
    "Let the browser blend the two scales smoothly, based on the width of the current viewport"];
static immutable string[3] demoDigits = ["1", "2", "3"];

/**
The demo, `width` units wide (the demo viewport: its own width is the basis
of every length inside, `Lay.container`); `showSpace` tints the spacing.
*/
Node utopiaDemo(ref Ui ui, int width, bool showSpace) @safe pure nothrow @nogc
{
    const mTint = showSpace ? Slot.spaceMargin : Slot.surface;
    const pTint = showSpace ? Slot.spacePadding : Slot.surface;
    // `pad` around `inner`: the band tinted, the content on the demo's background
    Node band(Lay lay, Slot tint, scope ChildFn inner)
        => ui.box(layout: lay, bg: tint, children: () => inner());
    return ui.box(layout: Lay(dir: Dir.column, w: Sizing.fixed(width), alignX: Align.center, container: true),
        bg: Slot.surface, children:
        // .demo-wrap: max-width 686, side and bottom borders s-l
        band(Lay(dir: Dir.column, w: Sizing.grow, maxW: Sizing.fixed(686), padLeft: spSL(), padRight: spSL(),
            padBottom: spSL()), mTint, () => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), bg: Slot.surface,
            children:
            // the header
            band(Lay(dir: Dir.row, w: Sizing.grow, alignY: Align.center, padTop: spML(), padBottom: spSL()), pTint,
                () => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, alignY: Align.center), bg: Slot.surface, children:
                    ui.box(layout: Lay(dir: Dir.stack, w: Sizing.fixed(spL()), h: Sizing.fixed(spL())), children:
                        ui.custom(paint: ui.painter(Circle()), w: Sizing.grow, h: Sizing.grow)),
                    ui.box(layout: Lay(w: Sizing.grow)),
                    ui.box(layout: Lay(dir: Dir.row, alignY: Align.center), children:
                        ui.text(text: "Menu", slot: Slot.dim, wrap: Wrap.none, size: stepM1()),
                        band(Lay(padLeft: spXsS()), mTint, () => ui.box(bg: Slot.surface, children:
                            ui.text(text: "Menu", slot: Slot.dim, wrap: Wrap.none, size: stepM1()))),
                        band(Lay(padLeft: spXsS()), mTint, () => ui.box(bg: Slot.surface, children:
                            ui.text(text: "Menu", slot: Slot.dim, wrap: Wrap.none, size: stepM1())))))),
            // h1, p: a top border m-l each
            band(Lay(dir: Dir.column, w: Sizing.grow, padTop: spML()), mTint, () => ui.box(layout: Lay(w: Sizing.grow),
                bg: Slot.surface, children: ui.text(text: demoTitle, slot: Slot.accent, wrap: Wrap.words, size: step5()))),
            band(Lay(dir: Dir.column, w: Sizing.grow, padTop: spML()), mTint, () => ui.box(layout: Lay(w: Sizing.grow),
                bg: Slot.surface, children: ui.text(text: demoBody, slot: Slot.dim, wrap: Wrap.words, size: step1()))),
            // the steps
            band(Lay(dir: Dir.column, w: Sizing.grow, padTop: spML()), mTint, () => ui.box(layout: Lay(w: Sizing.grow),
                scroll: Scroll(x: true, y: true), custom: ui.layout(demoSteps()), bg: Slot.surface, children:
                iota(0, 3).toUi(ui).mapByIndex!(i => band(Lay(dir: Dir.column, padX: spS(), padY: spS()),
                    showSpace ? Slot.spacePadding : Slot.sunken, // a step's border is its background when hidden
                    () => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), bg: Slot.sunken, children:
                        band(Lay(dir: Dir.column, w: Sizing.grow, padBottom: sp2xs()), showSpace ? Slot.spaceMargin : Slot.sunken, () => ui.box(
                            layout: Lay(w: Sizing.grow), bg: Slot.sunken, children:
                            ui.text(text: demoDigits[i], slot: Slot.dim, wrap: Wrap.none, size: step0()))),
                        ui.text(text: demoStepText[i], wrap: Wrap.words, size: step0())))))))));
}
