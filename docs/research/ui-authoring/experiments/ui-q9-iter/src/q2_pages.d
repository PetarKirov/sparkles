/**
UI-Q9 Q2's pages: fluid cards (container and surface basis), a dashboard and
a form on `Grid`, subgrid card rows and fieldsets, an auto-fit grid of fluid
cards, an overflow toolbar in a grid cell, a breakpoint, and — for the cost
comparison — the same dashboard as nested rows and columns, nested grids and
nested subgrids.

Every component is `@safe pure nothrow @nogc` and reads only its arguments,
`ui.surface` and the theme: no geometry.
*/
module q2_pages;

import uicore;
import fluid;
import grid;
import q9_a : overflowToolbar;
import q9_model : Item, Field;
import widgets_common : button;
import std.range : iota;

@safe pure nothrow @nogc:

// ── 1. fluid cards ──────────────────────────────────────────────────────────

/// The container card's own scale: 240 → 640 px of card width (24 → 64
/// cells on a terminal, where the type is fixed and space rounds to cells).
enum int cardFrom = 240, cardTo = 640;
struct CardScale
{
    Len title, body, padX, padY, gap;
}
enum CardScale guiCard = CardScale(Len.fluid(18, 28, cardFrom, cardTo, Basis.container),
    Len.fluid(14, 17, cardFrom, cardTo, Basis.container), Len.fluid(12, 32, cardFrom, cardTo, Basis.container),
    Len.fluid(8, 20, cardFrom, cardTo, Basis.container), Len.fluid(4, 12, cardFrom, cardTo, Basis.container));
enum CardScale termCard = CardScale(Len.init, Len.init, Len.fluid(1, 3, 24, 64, Basis.container),
    Len.fluid(0, 1, 24, 64, Basis.container), Len.fluid(0, 1, 24, 64, Basis.container));
CardScale cardScale(ref const Ui ui) => ui.surface.backend == Backend.gui ? guiCard : termCard;

/// A card whose type and padding follow its *own* width (it is the query
/// container): wherever it is put, it scales with the room it is given.
Node fluidCard(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(char)[] body = null, Sizing w = Sizing.grow, LayoutData data = LayoutData.init)
    => fluidCardWith(ui, cardScale(ui), title, body, w, data);

private Node fluidCardWith(ref Ui ui, in CardScale s, scope const(char)[] title, scope const(char)[] body,
    Sizing w, LayoutData data)
    => ui.box(layout: Lay(dir: Dir.column, w: w, container: true, padX: s.padX, padY: s.padY, gapL: s.gap),
        border: 1, bg: Slot.surface, data: data, sem: Sem(role: Role.group, merge: true), children:
        ui.text(text: title, slot: Slot.heading, wrap: Wrap.words, size: s.title),
        ui.text(text: body, wrap: Wrap.words, size: s.body));

/// The same card on the theme's Utopia tokens: it follows the *surface*.
Node surfaceCard(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(char)[] title = null,
    scope const(char)[] body = null, Sizing w = Sizing.grow, LayoutData data = LayoutData.init)
    => ui.box(layout: Lay(dir: Dir.column, w: w, padX: space(Space.s, Space.l), padY: space(Space.xs, Space.m),
        gapL: space(Space.xs2, Space.s)), border: 1, bg: Slot.surface, data: data,
        sem: Sem(role: Role.group, merge: true), children:
        ui.text(text: title, slot: Slot.heading, wrap: Wrap.words, size: step(2)),
        ui.text(text: body, wrap: Wrap.words, size: step(0)));

// ── (b) a breakpoint, at build, from the surface ────────────────────────────

/// Sidebar beside the content from 900 px (or 100 cells), stacked below.
Node shell(ref Ui ui, NamedOnly _ = NamedOnly.init, NamedOnly _children = NamedOnly.init,
    scope ChildFn[] panes...)
{
    const wide = ui.surface.w >= (ui.surface.backend == Backend.gui ? 900 : 100);
    return ui.box(layout: Lay(dir: wide ? Dir.row : Dir.column, w: Sizing.grow, gapL: space(Space.s)), children:
        ui.box(layout: Lay(w: wide ? Sizing.fixed(wide && ui.surface.backend == Backend.gui ? 240 : 24) : Sizing.grow),
            sem: Sem(role: Role.group), children: panes[0]()),
        ui.box(layout: Lay(w: Sizing.grow), children: panes[1]()));
}

// ── 2. the dashboard on Grid ────────────────────────────────────────────────

static immutable Track[3] dashCols = [minmax(fnPx(160), fnMaxContent), fr(), fitContent(Len.px(320))];
static immutable Track[3] dashRows = [autoTrack, fr(), autoTrack];
static immutable string[3] dashAreas = ["head head head", "nav main side", "nav foot foot"];
static immutable Track[1] kpiRepeat = [minmax(fnPx(200), fnFr)];

/// The dashboard's params (shown verbatim in NOTES.md).
Grid dashGrid() => Grid(cols: dashCols, rows: dashRows, areas: dashAreas,
    colGap: space(Space.s, Space.l), rowGap: space(Space.s, Space.m));

// Round 2: below `dashNarrow` the three columns' fixed minimums (a 160 px nav, 200 px tiles) overflow:
// one column, the areas stacked (a breakpoint at build, as `shell` does; the viewer showed it at 360 px).
static immutable Track[1] dashColsNarrow = [minmax(fnPx(0), fnFr())];
static immutable Track[5] dashRowsNarrow = [autoTrack, autoTrack, fr(), autoTrack, autoTrack];
static immutable string[5] dashAreasNarrow = ["head", "nav", "main", "side", "foot"];
/// Round 2: the width below which the dashboard stacks (px; cells on a terminal).
enum int dashNarrow = 640, dashNarrowCells = 64;

/// Round 2: the dashboard's grid for a surface `w` wide.
Grid dashGridFor(int w, Backend b) => w < (b == Backend.gui ? dashNarrow : dashNarrowCells)
    ? Grid(cols: dashColsNarrow, rows: dashRowsNarrow, areas: dashAreasNarrow, rowGap: space(Space.s, Space.m))
    : dashGrid();

/// KPI tiles: as many 200-px-or-wider columns as fit.
Grid kpiGrid() => Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, kpiRepeat), colGap: space(Space.xs, Space.s),
    rowGap: space(Space.xs, Space.s));

Node dashboard(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] tools = null,
    scope const(string)[] nav = null, scope const(Field)[] kpis = null, scope const(string)[] events = null)
    => ui.box(layout: Lay(w: Sizing.grow, h: Sizing.grow), custom: ui.layout(dashGridFor(ui.surface.w, ui.surface.backend)), children:
        // Round 3: the toolbar a spacing step from the heading (8 px read as flush beside a step-3 heading),
        // centred on it
        ui.box(layout: Lay(dir: Dir.row, gapL: space(Space.s, Space.m), alignY: Align.center, w: Sizing.grow), data: area("head"),
            sem: Sem(role: Role.toolbar), children:
            ui.text(text: "Operations", slot: Slot.heading, wrap: Wrap.none, size: step(3)),
            ui.overflowToolbar(items: tools)),
        ui.box(layout: Lay(dir: Dir.column, gapL: space(Space.xs2)), data: area("nav"), sem: Sem(role: Role.list),
            children: nav.toUi(ui).mapByIndex!(n => ui.text(text: n, wrap: Wrap.none))),
        ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(kpiGrid()), data: area("main"), children:
            kpis.toUi(ui).mapByIndex!(k => ui.fluidCard(title: k.value, body: k.label))),
        ui.box(layout: Lay(dir: Dir.column, gapL: space(Space.xs2)), data: area("side"), children:
            events.toUi(ui).mapByIndex!(e => ui.text(text: e, wrap: Wrap.words, size: step(-1)))),
        ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), data: area("foot"), children:
            ui.text(text: "All systems nominal", slot: Slot.dim, size: step(-1))));

/// The same page as nested rows and columns: the side column at a fixed
/// width, the KPI tiles in rows of `perRow` — what an author writes without
/// a grid (and what the grid computes for them at 1280 px).
Node dashboardFlow(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] tools = null,
    scope const(string)[] nav = null, scope const(Field)[] kpis = null, scope const(string)[] events = null,
    int navW = 160, int sideW = 320, int perRow = 3)
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, h: Sizing.grow, gapL: space(Space.s, Space.m)), children:
        ui.box(layout: Lay(dir: Dir.row, gapL: space(Space.s, Space.m), alignY: Align.center, w: Sizing.grow),
            sem: Sem(role: Role.toolbar), children:
            ui.text(text: "Operations", slot: Slot.heading, wrap: Wrap.none, size: step(3)),
            ui.overflowToolbar(items: tools)),
        ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, h: Sizing.grow, gapL: space(Space.s, Space.l)), children:
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.fixed(navW), gapL: space(Space.xs2)), sem: Sem(role: Role.list),
                children: nav.toUi(ui).mapByIndex!(n => ui.text(text: n, wrap: Wrap.none))),
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, gapL: space(Space.xs, Space.s)), children:
                kpiRows(ui, kpis, perRow)),
            ui.box(layout: Lay(dir: Dir.column, w: Sizing.fixed(sideW), gapL: space(Space.xs2)), children:
                events.toUi(ui).mapByIndex!(e => ui.text(text: e, wrap: Wrap.words, size: step(-1))))),
        ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow), children:
            ui.text(text: "All systems nominal", slot: Slot.dim, size: step(-1))));

private Node kpiRows(ref Ui ui, scope const(Field)[] kpis, int perRow)
    => iota(0, (kpis.length + perRow - 1) / perRow).toUi(ui).mapByIndex!(r => ui.box(layout: Lay(dir: Dir.row,
        w: Sizing.grow, gapL: space(Space.xs, Space.s)), children:
        kpis[r * perRow .. (r + 1) * perRow < kpis.length ? (r + 1) * perRow : kpis.length].toUi(ui)
            .mapByIndex!(k => ui.fluidCard(title: k.value, body: k.label))));

// ── 2b/3b. a form on Grid, fieldsets as subgrids ────────────────────────────

// Round 2: the value track was `minmax(0, 1fr)`: a `1fr` (`minmax(auto, 1fr)`) could not go below its longest
// value, so at 360 px the values ran past their fieldsets.
// Round 3: but below its longest word a value broke inside it (the viewer: "Europe/Londo|n"). The labels wrap
// now, in an `auto` track (min-content to max-content), and a value keeps its longest word whole
// (`minmax(min-content, 1fr)`): at 360 px the labels give way first, as CSS would lay it out.
static immutable Track[2] formCols = [autoTrack, minmax(fnMinContent, fnFr())];

Grid formGrid() => Grid(cols: formCols, colGap: space(Space.s), rowGap: space(Space.s));
/// A fieldset adopts the form's two columns; its rows are its own.
/// Round 1: label/value pairs are fragments, so plain row flow pairs them (no dense back-fill).
Grid fieldsetGrid() => Grid(subCols: true, rowGap: space(Space.xs));

struct FieldSet
{
    string legend;
    const(Field)[] fields;
}

/// A form whose label column aligns across fieldsets: each fieldset is a
/// subgrid spanning both columns, so its labels size the form's first track.
Node subgridForm(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(FieldSet)[] sets = null)
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(formGrid()), children:
        sets.toUi(ui).mapByIndex!(s => ui.box(layout: Lay(w: Sizing.grow, padX: space(Space.s), padY: space(Space.xs)),
            border: 1, custom: ui.layout(fieldsetGrid()), data: cell(col: 1, colEnd: -1), sem: Sem(role: Role.group),
            children:
            ui.text(text: s.legend, slot: Slot.heading, data: cell(col: 1, colEnd: -1), size: step(1)),
            s.fields.toUi(ui).mapByIndex!(f => ui.fragment(children:
                ui.box(layout: Lay(w: Sizing.grow), data: cell(col: 1),
                    children: ui.text(text: f.label, slot: Slot.dim, wrap: Wrap.words)),
                ui.box(layout: Lay(w: Sizing.grow), data: cell(col: 2),
                    bg: Slot.sunken, children: ui.text(text: f.value, wrap: Wrap.words)))))));

/// The same form with `Sizing.group` (Q9's mechanism, now a participation
/// in the form's size scope): label column aligned, no grid.
/// Round 3: below `formNarrow` each field stacks its label over its value: a size group cannot let its
/// labels shrink, so at 360 px the values were narrower than their longest word ("ada@example.org").
Node groupForm(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(FieldSet)[] sets = null)
    => ui.surface.w < (ui.surface.backend == Backend.gui ? formNarrow : formNarrowCells) ? groupFormStacked(ui, sets) : ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, gapL: space(Space.s)), sizeScope: true, children:
        sets.toUi(ui).mapByIndex!(s => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, padX: space(Space.s),
            padY: space(Space.xs), gapL: space(Space.xs)), border: 1, sem: Sem(role: Role.group), children:
            ui.text(text: s.legend, slot: Slot.heading, size: step(1)),
            s.fields.toUi(ui).mapByIndex!(f => ui.box(layout: Lay(dir: Dir.row, w: Sizing.grow, gapL: space(Space.s)),
                children:
                ui.box(layout: Lay(w: Sizing.group(1)), children: ui.text(text: f.label, slot: Slot.dim, wrap: Wrap.none)),
                ui.box(layout: Lay(w: Sizing.grow), bg: Slot.sunken, children:
                    ui.text(text: f.value, wrap: Wrap.words)))))));

// ── 3a. cards whose rows align across a row of cards (subgrid rows) ─────────

static immutable Track[1] cardRepeat = [minmax(fnPx(220), fnFr)];

Grid cardRowGrid() => Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, cardRepeat), colGap: space(Space.s),
    rowGap: Len.px(0));
/// A card spans three of the row's tracks and adopts them.
Grid cardGrid() => Grid(subRows: true);

struct CardData
{
    string title, body;
    const(Item)[] actions;
}

Node alignedCards(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(CardData)[] cards = null)
    => alignedCardsWith(ui, cardScale(ui), cards);

private Node alignedCardsWith(ref Ui ui, in CardScale s, scope const(CardData)[] cards)
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(cardRowGrid()), children:
        cards.toUi(ui).mapByIndex!(c => ui.box(layout: Lay(w: Sizing.grow, container: true, padX: s.padX,
            padY: s.padY), border: 1, bg: Slot.surface, custom: ui.layout(cardGrid()), data: cell(rowSpan: 3),
            sem: Sem(role: Role.group), children:
            ui.text(text: c.title, slot: Slot.heading, wrap: Wrap.words, size: s.title, data: cell(align_: GA.end)),
            ui.text(text: c.body, wrap: Wrap.words, size: s.body, data: cell(align_: GA.start)),
            ui.box(layout: Lay(dir: Dir.row, gap: 8), data: cell(align_: GA.end), children:
                c.actions.toUi(ui).mapKeyed!(a => a.key, a => ui.button(label: a.label))))));

// ── 4. an auto-fit grid of fluid cards ──────────────────────────────────────

static immutable Track[1] fluidRepeat = [minmax(fnPx(260), fnFr)];
static immutable Track[1] fluidRepeatCells = [minmax(fnPx(30), fnFr)];

Grid fluidGrid(bool cells) => Grid(colRepeat: AutoRepeat(RepeatMode.autoFit, 0, cells ? fluidRepeatCells : fluidRepeat),
    colGap: cells ? space(Space.s) : space(Space.s, Space.l), rowGap: cells ? space(Space.xs) : space(Space.s));

Node fluidCardGrid(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Field)[] cards = null)
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(fluidGrid(ui.surface.backend == Backend.terminal)),
        children: cards.toUi(ui).mapByIndex!(c => ui.fluidCard(title: c.label, body: c.value)));

// ── 5. an overflow toolbar inside a grid cell ───────────────────────────────

static immutable Track[3] barCols = [px(120), fr(), fr()];

Node toolbarInGrid(ref Ui ui, NamedOnly _ = NamedOnly.init, scope const(Item)[] tools = null)
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Grid(cols: barCols, colGap: Len.px(10))), children:
        ui.text(text: "Title", wrap: Wrap.none),
        ui.box(layout: Lay(w: Sizing.grow), children: ui.overflowToolbar(items: tools)),
        ui.text(text: "Status", wrap: Wrap.none));

// ── cost: nested grids, nested subgrids ─────────────────────────────────────

static immutable Track[2] nestCols = [autoTrack, fr()];

/// A grid whose second cell is a grid whose second cell is … `depth` deep:
/// every level asks its child grid for min-, max-content and heights.
Node nestedGrids(ref Ui ui, int depth, bool sub = false, bool top = true)
    => ui.box(layout: Lay(w: Sizing.grow), custom: ui.layout(Grid(cols: sub && !top ? null : nestCols[],
        subCols: sub && !top, colGap: Len.px(4))), data: sub && !top ? cell(col: 1, colEnd: -1) : LayoutData.init, children:
        ui.text(text: "label", wrap: Wrap.none),
        ui.text(text: "some wrapping words here", wrap: Wrap.words),
        depth > 0 ? nestedGrids(ui, depth - 1, sub, false) : ui.text(text: "leaf"));

/// Round 3: the width below which the size-group form stacks its fields (px; cells on a terminal).
enum int formNarrow = 480, formNarrowCells = 48;

private Node groupFormStacked(ref Ui ui, scope const(FieldSet)[] sets)
    => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, gapL: space(Space.s)), sizeScope: true, children:
        sets.toUi(ui).mapByIndex!(s => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow, padX: space(Space.s),
            padY: space(Space.xs), gapL: space(Space.xs)), border: 1, sem: Sem(role: Role.group), children:
            ui.text(text: s.legend, slot: Slot.heading, size: step(1)),
            s.fields.toUi(ui).mapByIndex!(f => ui.box(layout: Lay(dir: Dir.column, w: Sizing.grow), children:
                ui.text(text: f.label, slot: Slot.dim, wrap: Wrap.words),
                ui.box(layout: Lay(w: Sizing.grow), bg: Slot.sunken, children:
                    ui.text(text: f.value, wrap: Wrap.words)))))));
