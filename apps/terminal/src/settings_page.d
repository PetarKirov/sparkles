/**
The settings page (`TSP5`–`TSP8`, mockups G3 and G4): the shared settings
pane over `TerminalConfig` (`settings_store`), laid out as sections with
inline controls (`sparkles.ui.components.property_sections`) and a keys
section edited by capture (`sparkles.ui.components.chord_capture`).

$(UL
    $(LI $(B Where:) a full-screen page on a touch screen, a modal panel on
    the desktop (`TSP6`); a tap outside the panel closes it.)
    $(LI $(B Order:) every section starts expanded, sections and leaves in
    `TerminalConfig`'s declaration order (`TSP7`); an aggregate or array is a
    drill-in level, and Back (`Esc`, `q`) pops a level before it closes.)
    $(LI $(B Edits) go through the pane's edits by path, so they are
    range-checked, refusable inline, undoable and autosaved (`TSP2`,
    `TSP3`); each commit hands its apply bits to the embedder, which applies
    them to the running panes (`TCF8`). The toast at the bottom names the
    change and offers Undo — the property tree's history.)
    $(LI $(B Keys) (`TSP8`): a row per binding of the merged table; activating
    one captures the new chord (each key in turn for a sequence); a conflict
    offers Swap, Bind both or Cancel; a reserved key is refused with the
    reason; the result is the `keys` overlay (`TKM8`). A binding's undo is
    the overlay before it.)
)

The keyboard: arrows or `j`/`k` move, `←`/`→` (`h`/`l`, `-`/`+`) step or
cycle, Enter acts, `/` filters, `r` resets, `u` undoes; Ctrl, Alt and Super
chords are declined to the table, and so are `Esc`/`q`/Enter outside a text
field (the `Surface` contract).
*/
module settings_page;

import sparkles.ui.glyphs : ActionIcon, iconText;
import core.time : MonoTime, seconds;

import std.conv : text;

import sparkles.input : mousePointer, touchPointer;
import sparkles.input.events : Key, KeyAction, KeyEvent, PointerEvent, WheelEvent;
import sparkles.ui.components.chord_capture : CaptureConflict, CaptureHit, CapturePhase,
    CaptureResolution, ChordCapture, chordCaptureView, pathLabel;
import sparkles.ui.components.property_sections : choiceLabel, decodeSectionHit, sectionHitCount,
    sectionHeader, sectionHit, SectionItem, SectionPart, SectionsOptions, sentenceCase,
    naturalCells, unquoted;
import sparkles.ui.components.settings_pane : SettingsResult, SettingsToast;
import sparkles.ui.editor.keys : EditorTarget, editorBinds;
import sparkles.ui.components.settings_sections : SettingsSections;
import sparkles.ui.geometry : Constraints, Insets, Point, Size, SizeSpec;
import sparkles.ui.keymap : acceptsTyped, Chord, ShiftReq;
import sparkles.ui.layout : Frame, layout;
import sparkles.ui.property_tree : LeafKind, PropertyNode;
import sparkles.ui.style : BorderStyle, Decoration, FontRole, Slot, TextStyle, TypeStep;
import sparkles.ui.widget : Align, Builder, TextSpan, Widget, WidgetKind, WidgetTree;
import sparkles.base.sync.mutex : Mutex;
import sparkles.rex : RexClient, RexControl, RexEndpoint, RexError, RexLoop, RexScheme, RexSshDesk;

import chrome : cachedChromeLayout, chromeFaceKey, prepareScrolledPage;
import keymap : Binding, isReserved, KeysConfig, leaderChord, leaderMark, TermCommand,
    TermScope, terminalBindings;
import page_kit : adoptContext, barSpec, header, hitBlock, presentBar, ScrollBody, scrollSeconds;
import sparkles.ui.components.chrome : fracByte, scrollbar;
import settings : RexHostConfig, TerminalConfig;
import settings_store : TerminalApply, TerminalSettingsPane, TerminalSettingsStore;
import surfaces : Placement, PointerAffordances, PointerSurface, Scrollable, Surface,
    SurfaceContext;
import sparkles.ui.pointer_affordance : Affordance;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;

/// The page's own targets, by their index in its `"terminal.settings"` block.
private enum SettingsControl : ubyte
{
    scrim,       /// around the desktop's panel: closes it
    panel,       /// the panel itself: takes the tap
    back,
    filter,
    filterClear,
    undo,        /// the toast's Undo
    keysHeader,  /// the keys section's header
}

/// The page's hit keys (`INP27`): its controls; the chord capture's buttons
/// (by `CaptureHit`); the binding rows and their ✎ (by binding); the
/// property rows (`sectionHit`'s numbering, from the block's base).
private enum HitKey controlsKey = HitKey("terminal.settings");
/// ditto
private enum HitKey captureKey = HitKey("terminal.settings.capture");
/// ditto
private enum HitKey bindingsKey = HitKey("terminal.settings.bindings");
/// ditto
private enum HitKey bindingEditsKey = HitKey("terminal.settings.binding-edits");
/// ditto
private enum HitKey sectionsKey = HitKey("terminal.settings.sections");

/// The `keys` field: the page shows the bindings in its place.
private enum keysPath = "keys";

/// What the Rex hosts rows do (`TRX11`).
private enum RexAction : ubyte
{
    add, delete, up, down, test
}

/// The Rex host action rows' hit block.
private enum HitKey rexActionKey = HitKey("terminal.settings.rex-actions");

/// One binding of the merged table, as the keys section lists it.
struct BindingRow
{
    TermScope scope_;   ///
    TermCommand cmd;    ///
    Chord[] path;       /// as the table has it, the leader substituted
    string label;       /// what it does ("Split right")
    string defaultPath; /// the command's default chord, for the subtitle
    bool changed;       /// the path is the user's, not the defaults'
}

/**
The bindings the keys section lists: every command row of the pane and the
exit prompt — not prefixes, not the overlays' universal keys (`KBD1`), not
ranged rows (`1`–`9`) — in table order.
*/
BindingRow[] bindingRows(TerminalConfig c, out Chord leader) @safe
{
    import sparkles.ui.components.chord_capture : pathLabelOf = pathLabel;

    string[] ignored;
    leader = leaderChord(c.lantern.leader, ignored);
    const table = terminalBindings(leader, c.keys, ignored);
    const defaults = terminalBindings(leader, KeysConfig.init, ignored);
    BindingRow[] rows;
    foreach (ref b; table)
    {
        if (b.group.length || b.cmd == TermCommand.none)
            continue;
        if (b.scope_ != TermScope.pane && b.scope_ != TermScope.prompt)
            continue;
        bool ranged;
        foreach (i; 0 .. b.depth)
            ranged |= b.path[i].chEnd != 0;
        if (ranged)
            continue;
        BindingRow r = {scope_: b.scope_, cmd: b.cmd, path: b.path[0 .. b.depth].dup,
            label: sentenceCase(b.desc)};
        bool inDefaults;
        foreach (ref d; defaults)
        {
            if (d.group.length || d.scope_ != b.scope_ || d.cmd != b.cmd)
                continue;
            if (samePath(d.path[0 .. d.depth], r.path))
                inDefaults = true;
            if (!r.defaultPath.length)
                r.defaultPath = pathLabelOf(d.path[0 .. d.depth], leader);
        }
        r.changed = !inDefaults;
        rows ~= r;
    }
    return rows;
}

private bool samePath(in Chord[] a, in Chord[] b) @safe pure nothrow @nogc
{
    if (a.length != b.length)
        return false;
    foreach (i; 0 .. a.length)
        if (!acceptsTyped(a[i], b[i]) && !acceptsTyped(b[i], a[i]))
            return false;
    return true;
}

/// `path` in the overlay's wire form: the leader spelled as the placeholder.
private auto wirePath(in Chord[] path, in Chord leader) @safe pure nothrow @nogc
{
    import sparkles.ui.keymap_config : ChordPathOf;

    ChordPathOf!leaderMark p;
    p.depth = cast(ubyte) path.length;
    foreach (i, ref c; path)
        p.path[i] = acceptsTyped(leader, c) ? Chord(key: Key.char_, ch: leaderMark) : c;
    return p;
}

/// A deep copy of an overlay: the page never edits the running value's AAs.
private KeysConfig copyKeys(KeysConfig k) @safe
{
    KeysConfig r;
    foreach (s, inner; k)
        r[s] = inner.dup;
    return r;
}

/**
The overlay that binds `row`'s command to `path` (`TKM8`): `replace` unbinds
the old path, `swap` gives it the command `path` ran, `both` keeps it.
*/
KeysConfig rebind(KeysConfig keys, in BindingRow row, in Chord[] path,
    CaptureResolution how, TermCommand displaced, in Chord leader) @safe
{
    import std.typecons : Nullable, nullable;

    auto r = copyKeys(keys);
    const neu = wirePath(path, leader), old = wirePath(row.path, leader);
    if (neu == old)
        return r;
    if (row.scope_ !in r)
        r[row.scope_] = null;
    const TermCommand cmd = row.cmd;
    r[row.scope_][neu] = nullable(cast() cmd);
    final switch (how)
    {
        case CaptureResolution.replace:
            r[row.scope_][old] = Nullable!TermCommand.init;
            break;
        case CaptureResolution.swap:
            r[row.scope_][old] = nullable(displaced);
            break;
        case CaptureResolution.both:
            break;
    }
    return r;
}

/// The page.
final class SettingsPage : Surface, PointerSurface, Scrollable, PointerAffordances
{
    /// The store the page edits; the embedder applies what it says.
    TerminalSettingsStore* store;
    /// ditto
    TerminalSettingsPane* pane;
    /// A text field took focus on a touch screen: the embedder raises the
    /// soft keyboard and clears it.
    bool wantsKeyboard;
    /// The page left the stack.
    bool closed;

    /// Version reported to a Rex server when testing a host.
    string rexVersionText = "dev";
    /// Who answers what the test of an SSH host asks.
    RexSshDesk rexDesk;

    private void delegate(uint apply) @system applyFn;
    private SettingsSections sections;
    private ref string[] levels() @safe return => sections.levels;
    private ref bool[string] folded() @safe return => sections.folded;
    private ref string openDropdown() @safe return => sections.openDropdown;
    private Item[] items;
    private ref size_t focus() @safe return => sections.focus;
    private bool focusMoved;
    private ScrollBody scrollBody; // the body's scroll and bar (`SCV12`)
    private BindingRow[] bindings;
    private Chord leader;
    private ChordCapture capture;
    private size_t captureRow = size_t.max;
    private KeysConfig[] keysUndo;
    private Toast toast;
    private bool touch;
    private SectionsOptions opts; // the last build's, so a hit reads the row as drawn
    // The blocks the last build numbered its targets from; asked for on
    // every build, the memoised ones included.
    private HitBlock controls, captureHits, bindingHits, bindingEditHits, sectionHits, rexActionHits;
    private Mutex rexTestLock;
    private int rexTestSeq, rexTestSeen;
    private string rexTestMessage;
    // The host asks for the tree on every tick, and building it allocates
    // every row: an idle page hands back the last one. Input marks it stale;
    // the rest of what it shows is the key.
    private WidgetTree memoTree;
    private Frame[] measured;
    private uint viewport;
    private BuildKey memoKey;
    private bool stale = true;

    private static struct BuildKey
    {
        SurfaceContext ctx;
        int cols;
        int[6] faces;
        HitBlock[5] blocks;
    }

    private MotionKey memoMotion;
    private static struct MotionKey
    {
        double pos;
        ubyte expand, fade;
        bool lit, held;
    }

    private MotionKey motionKey() const @safe
        => MotionKey(scrollBody.motion.pos,
            scrollBody.expandPercent,
            scrollBody.fadePercent, scrollBody.lit, scrollBody.held);

    private static struct Item
    {
        enum Kind : ubyte { section, keysHeader, binding, rexAdd, rexDelete, rexUp, rexDown, rexTest }
        Kind kind;
        SectionItem si;
        size_t binding;
        size_t rexHost;
    }

    private static struct Toast
    {
        string text;
        bool undo;     // the property tree's
        bool keysUndo; // the overlay before a binding edit
        MonoTime until;
    }

    /// Opens over `store`; `apply` receives every commit's `TerminalApply`
    /// bits once the running value holds it.
    this(TerminalSettingsStore* store, void delegate(uint apply) @system apply) @system
    {
        this.store = store;
        applyFn = apply;
        pane = new TerminalSettingsPane;
        store.mount(*pane);
        // Every section starts expanded (`TSP7`): the whole tree is built.
        pane.tv.open = typeof(pane.tv.open).allOpen;
        pane.refresh();
        bindings = bindingRows(store.resolved, leader);
    }

    // ── Surface ─────────────────────────────────────────────────────────────

    Placement placement() const @safe => Placement.page;

    /// `PointerAffordances` (`INP29`): the filter and a setting's text field
    /// are text to type in (the pane says which, `sectionAffordance`), the
    /// panel's background and the scrim only take a tap; the rest are controls.
    Affordance affordanceOf(size_t id) const @safe
    {
        if (id == 0 || id == controls[SettingsControl.panel]
            || id == controls[SettingsControl.scrim])
            return Affordance.inert;
        if (id == controls[SettingsControl.filter])
            return Affordance.text;
        if (pane !is null && sectionHits.contains(id))
            return pane.sectionAffordance(sectionHits, id);
        return Affordance.activate;
    }

    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @trusted
    {
        claimHits(hits);
        pollRexTest();
        touch = ctx.touch;
        const rows = ctx.cellH > 0 ? ctx.area.height / ctx.cellH : 24;
        // A phone: the whole area. The desktop: a modal panel (`TSP6`).
        int w = cols, h = rows;
        if (!touch)
        {
            w = cols - 4 < 96 ? cols - 4 : 96;
            if (w < 40)
                w = cols;
            h = rows - 2 > 12 ? rows - 2 : rows;
        }
        if (toast.text.length && MonoTime.currTime > toast.until)
        {
            toast = Toast.init;
            stale = true;
        }
        // The focused terminal's cursor is irrelevant to a full-page surface.
        SurfaceContext pageCtx = ctx;
        pageCtx.subject = typeof(pageCtx.subject).init;
        const key = BuildKey(pageCtx, cols, chromeFaceKey(),
            [controls, captureHits, bindingHits, bindingEditHits, sectionHits]);
        if (!stale && memoTree.nodes.length && key == memoKey)
        {
            if (motionKey() != memoMotion)
                updateScroll(cols, rows);
            return memoTree;
        }
        items = buildItems();
        if (focus >= items.length)
            focus = items.length ? items.length - 1 : 0;

        Builder b;
        uint[] itemIds;
        opts = SectionsOptions(targetRows: ctx.targetRows, width: w - 2, touch: touch);
        const opt = opts;
        foreach (i, ref it; items)
            itemIds ~= itemWidget(b, i, it, opt);
        const port = b.add(Widget(kind: WidgetKind.column, children: itemIds,
            width: SizeSpec.grow(), height: SizeSpec.grow(), clipX: true, clipY: true));
        // The overlay bar (`SCV13`) in the column at the body's right.
        adoptContext(scrollBody, ctx);
        const bar = scrollbar(b, barSpec(scrollBody), 0);
        b.nodes[bar].height = SizeSpec.grow();
        const body_ = b.add(Widget(kind: WidgetKind.row, children: [port, bar],
            width: SizeSpec.grow(), height: SizeSpec.grow()));

        uint[] page = [titleBar(b, ctx), filterRow(b, ctx), body_];
        if (!touch)
            page ~= b.add(Widget(kind: WidgetKind.text, slot: Slot.muted,
                textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.caption),
                text: "↑↓ move · ←→ change · ↵ act · / filter · r reset · u undo · Esc back",
                padding: Insets(0, 1, 0, 1), height: SizeSpec.fixed(1), clipX: true));
        const column_ = b.add(Widget(kind: WidgetKind.column, children: page,
            width: SizeSpec.fixed(w), height: SizeSpec.fixed(h)));
        uint[] layers = [column_];
        if (toast.text.length)
            layers ~= toastLayer(b, w, h, ctx.targetRows);
        const panel = b.add(Widget(kind: WidgetKind.stack, children: layers,
            width: SizeSpec.fixed(w), height: SizeSpec.fixed(h), hitId: controls[SettingsControl.panel],
            slot: Slot.surface, paintBackground: true,
            decoration: touch ? Decoration.init : Decoration(borderStyle: BorderStyle.solid,
                borderWidth: Insets.all(1), borderSlot: Slot.border, borderRadius: 6)));
        const root = b.add(Widget(kind: WidgetKind.column, children: [panel],
            width: SizeSpec.fixed(cols), height: SizeSpec.fixed(rows),
            alignX: Align.center, alignY: Align.center,
            hitId: touch ? 0 : controls[SettingsControl.scrim]));
        auto tree = b.finish(root);
        // Every row's text wraps here, which a phone takes most of a second
        // over: an unchanged page reuses the last layout, and the scroll
        // offsets below go into a copy, keeping the cached tree as built.
        auto frames = cachedChromeLayout(tree, cols, rows);
        measured = frames;
        viewport = port;
        const view = frames[port].rect;
        int contentBottom = view.y;
        foreach (id; itemIds)
            contentBottom = frames[id].rect.y + frames[id].rect.height;
        scrollBody.content = contentBottom - view.y;
        scrollBody.viewport = view.height;
        scrollBody.barNode = bar;
        auto m = &scrollBody.motion();
        if (m.pos > scrollBody.limit)
            m.jumpTo(scrollBody.limit, scrollBody.limit);
        if (focusMoved && focus < itemIds.length)
        {
            const r = frames[itemIds[focus]].rect;
            const top = r.y - view.y, bottom = top + r.height;
            const from = m.mode == m.mode.easing ? m.target : m.pos;
            if (top < from)
                m.scrollTo(top, scrollBody.limit);
            else if (bottom > from + view.height)
                m.scrollTo(bottom - view.height, scrollBody.limit);
            focusMoved = false;
        }
        memoTree = tree;
        memoKey = key;
        stale = false;
        updateScroll(cols, rows);
        return memoTree;
    }

    private void updateScroll(int cols, int rows) @safe
    {
        // Keep previously placed trees intact, including their hit geometry.
        memoTree.nodes = memoTree.nodes.dup;
        auto m = &scrollBody.motion();
        memoTree.nodes[viewport].childOffset = Point(0, cast(int) m.whole);
        memoTree.nodes[viewport].childOffsetFracY = m.frac;
        memoMotion = motionKey();
        with (memoTree.nodes[scrollBody.barNode])
        {
            barContent = scrollBody.content;
            barViewport = scrollBody.viewport;
            barOffset = m.whole;
            barOffsetFrac = fracByte(m.frac);
        }
        presentBar(memoTree.nodes[scrollBody.barNode], scrollBody);
        prepareScrolledPage(memoTree, measured, viewport, cols, rows);
    }

    // Asks for this frame's blocks: every build asks, a memoised one too, so
    // the ids the reused tree carries stay the page's.
    private void claimHits(ref HitRegistry hits) @safe
    {
        controls = hits.block(controlsKey, SettingsControl.max + 1);
        captureHits = hits.block(captureKey, CaptureHit.max + 1);
        bindingHits = hitBlock(hits, bindingsKey, bindings.length);
        bindingEditHits = hitBlock(hits, bindingEditsKey, bindings.length);
        // The sections block numbers every part of every node.
        const nodes = pane.tree.data.nodes.length;
        sectionHits = hitBlock(hits, sectionsKey, sectionHitCount(nodes));
        const rexHosts = store.resolved.rex.hosts.length;
        rexActionHits = hitBlock(hits, rexActionKey, 1 + (rexHosts ? rexHosts : 1) * 4);
    }

    bool activate(size_t id) @system
    {
        stale = true;
        size_t i;
        if (controls.indexOf(id, i))
            return control(cast(SettingsControl) i);
        if (captureHits.indexOf(id, i))
        {
            if (i >= CaptureHit.min)
                captureButton(cast(CaptureHit) i);
            return false;
        }
        if (bindingHits.indexOf(id, i) || bindingEditHits.indexOf(id, i))
        {
            focusOnBinding(i);
            startCapture(i);
            return false;
        }
        size_t rex;
        if (rexActionHits.indexOf(id, rex))
        {
            rexActionActivate(rex);
            return false;
        }
        uint node, part;
        if (decodeSectionHit(sectionHits, id, node, part))
            sectionPart(node, part);
        return false;
    }

    private bool control(SettingsControl c) @system
    {
        final switch (c)
        {
            case SettingsControl.scrim:
                return close();
            case SettingsControl.panel:
                return false;
            case SettingsControl.back:
                if (levels.length)
                    popLevel();
                else
                    return close();
                return false;
            case SettingsControl.filter:
                if (!pane.tv.searching)
                {
                    pane.tv.filterStart();
                    pane.refresh();
                }
                wantsKeyboard = touch;
                return false;
            case SettingsControl.filterClear:
                if (pane.tv.searching || pane.tv.filterQuery.length)
                {
                    pane.tv.filterStart();
                    cast(void) pane.tv.filterKey(KeyEvent(Key.escape));
                    pane.refresh();
                }
                return false;
            case SettingsControl.undo:
                undo();
                return false;
            case SettingsControl.keysHeader:
                toggleFold(keysPath);
                return false;
        }
    }

    bool pointer(in PointerEvent p, in WidgetTree tree,
        scope const(Frame)[] frames, Size cellPixels = Size(1, 1)) @system
    {
        SettingsResult result;
        const used = sections.pointer(*pane, p, tree, frames, sectionHits, result, touch,
            cellPixels);
        if (used)
        {
            stale = true;
            foreach (i, ref const item; items)
                if (item.kind == Item.Kind.section
                    && pane.tree.data.nodes[item.si.node].value.path == sections.dragPath)
                    focus = i;
            note(result);
        }
        return used;
    }

    void cancelPointer() @system
    {
        note(sections.cancel(*pane));
        stale = true;
    }

    bool confirm() @system
    {
        stale = true;
        primary();
        return false;
    }

    void cancel() @system
    {
        stale = true;
        cast(void) close();
    }

    bool key(in KeyEvent k) @system
    {
        if (sections.drag.active && (k.key == Key.escape || k.key == Key.back))
        {
            cancelPointer();
            return true;
        }
        if (k.action == KeyAction.release)
            return capture.open || pane.textEditing || pane.tv.searching;
        stale = true;

        // The capture owns every key, chords and Esc included (`TSP8`).
        if (capture.listening)
        {
            const ph = capture.feed(k, (in Chord c) => reservedReason(c),
                (in Chord[] p) => conflictOf(p));
            settleCapture(ph);
            return true;
        }
        if (capture.phase == CapturePhase.conflict)
        {
            if (k.key == Key.escape || k.key == Key.back)
                captureButton(CaptureHit.cancel);
            else if (k.key == Key.enter)
                captureButton(CaptureHit.swap);
            return true;
        }

        // A text field owns the keys while open; a chord its editor does not
        // bind (Ctrl-C) goes back to the host.
        if (pane.textEditing)
        {
            if ((k.mods.ctrl || k.mods.alt || k.mods.super_)
                && !editorBinds(k, EditorTarget.terminal))
                return false;
            note(pane.handleKey(k));
            return true;
        }
        if (pane.tv.searching)
        {
            if (k.key == Key.down || k.key == Key.up)
            {
                cast(void) pane.tv.filterKey(KeyEvent(Key.enter));
                return key(k);
            }
            if (k.mods.ctrl || k.mods.alt || k.mods.super_)
                return false;
            if (k.key == Key.back)
                cast(void) pane.tv.filterKey(KeyEvent(Key.escape));
            else
                cast(void) pane.tv.filterKey(k);
            pane.refresh();
            focus = 0;
            scrollBody.motion.jumpTo(0, scrollBody.limit);
            return true;
        }

        if (k.mods.ctrl || k.mods.alt || k.mods.super_)
            return false;
        switch (k.key)
        {
            case Key.escape:
            case Key.back:
                if (openDropdown.length)
                    openDropdown = null;
                else if (levels.length)
                    popLevel();
                else if (pane.tv.filterQuery.length)
                {
                    pane.tv.filterStart();
                    cast(void) pane.tv.filterKey(KeyEvent(Key.escape));
                    pane.refresh();
                }
                else
                    return false; // closes, through the table
                return true;
            case Key.down:
                moveFocus(1);
                return true;
            case Key.up:
                moveFocus(-1);
                return true;
            case Key.pageDown:
                moveFocus(8);
                return true;
            case Key.pageUp:
                moveFocus(-8);
                return true;
            case Key.home:
                moveFocus(-cast(int) items.length);
                return true;
            case Key.end:
                moveFocus(cast(int) items.length);
                return true;
            case Key.left:
                stepFocused(-1);
                return true;
            case Key.right:
                stepFocused(1);
                return true;
            case Key.char_:
                switch (k.ch)
                {
                    case 'j':
                        moveFocus(1);
                        return true;
                    case 'k':
                        moveFocus(-1);
                        return true;
                    case 'h':
                    case '-':
                        stepFocused(-1);
                        return true;
                    case 'l':
                    case '+':
                    case '=':
                        stepFocused(1);
                        return true;
                    case '/':
                        pane.tv.filterStart();
                        pane.refresh();
                        return true;
                    case 'r':
                        if (auto n = focusedLeaf())
                            note(pane.resetAt(n.path));
                        return true;
                    case 'u':
                        undo();
                        return true;
                    case 'U':
                        note(pane.handleKey(k));
                        return true;
                    case ' ':
                        primary();
                        return true;
                    default:
                        return false;
                }
            default:
                return false;
        }
    }

    // ── Scrollable ──────────────────────────────────────────────────────────

    void scroll(in WheelEvent w) @system
    {
        scrollBody.scroll(w, scrollSeconds());
    }

    /// ditto
    bool animate(float dt) @system => scrollBody.animate(dt);

    /// ditto
    ScrollBody* scrolling() @safe return => &scrollBody;

    // ── the rows ────────────────────────────────────────────────────────────

    private Item[] buildItems() @trusted
    {
        Item[] r;
        const searching = pane.tree.searching;
        const sec = sections.items(*pane);
        bool keysPlaced;
        foreach (ref s; sec)
        {
            if (pane.tree.data.nodes[s.node].value.path == keysPath)
            {
                keysPlaced = true;
                r ~= keysItems();
                continue;
            }
            r ~= Item(Item.Kind.section, s);
        }
        // The bindings match a query by their own words (the tree's search
        // sees only the overlay as a whole).
        if (!keysPlaced && !levels.length && searching)
            r ~= keysItems();
        const level = levels.length ? levels[$ - 1] : null;
        if (!searching && level == "rex.hosts")
            r ~= Item(Item.Kind.rexAdd);
        else if (!searching)
        {
            const idx = hostIndex(level);
            if (idx >= 0 && idx < store.resolved.rex.hosts.length)
            {
                r ~= Item(Item.Kind.rexUp, rexHost: cast(size_t) idx);
                r ~= Item(Item.Kind.rexDown, rexHost: cast(size_t) idx);
                r ~= Item(Item.Kind.rexTest, rexHost: cast(size_t) idx);
                r ~= Item(Item.Kind.rexDelete, rexHost: cast(size_t) idx);
            }
        }
        return r;
    }

    private Item[] keysItems() @safe
    {
        import std.algorithm.searching : canFind;
        import sparkles.base.text.case_text : unicodeLower;

        Item[] r;
        const q = pane.tv.filterQuery.unicodeLower;
        size_t[] shown;
        foreach (i, ref row; bindings)
            if (!q.length || row.label.unicodeLower.canFind(q)
                || pathLabel(row.path, leader).unicodeLower.canFind(q))
                shown ~= i;
        if (q.length && !shown.length)
            return r;
        r ~= Item(Item.Kind.keysHeader);
        if ((keysPath in folded) !is null && !q.length)
            return r;
        foreach (i; shown)
            r ~= Item(Item.Kind.binding, SectionItem.init, i);
        return r;
    }

    private uint itemWidget(ref Builder b, size_t index, ref Item it, in SectionsOptions opt)
        @trusted
    {
        const focused = index == focus && !touch;
        final switch (it.kind)
        {
            case Item.Kind.keysHeader:
            {
                size_t n;
                foreach (ref x; items)
                    n += x.kind == Item.Kind.binding;
                const q = pane.tv.filterQuery.length;
                return sectionHeader(b, "Keys", q ? text("keys · ", n, " matches") : "keys",
                    (keysPath in folded) !is null && !q, controls[SettingsControl.keysHeader], opt);
            }
            case Item.Kind.binding:
                return bindingWidget(b, it.binding, focused, opt);
            case Item.Kind.rexAdd:
                return rexActionWidget(b, "＋ Add host", "Save a new Rex host",
                    rexActionId(RexAction.add, 0), focused, opt);
            case Item.Kind.rexDelete:
                return rexActionWidget(b, "Delete host", "Remove this saved host",
                    rexActionId(RexAction.delete, it.rexHost), focused, opt);
            case Item.Kind.rexUp:
                return rexActionWidget(b, "Move host up", "Earlier in rex.hosts",
                    rexActionId(RexAction.up, it.rexHost), focused, opt);
            case Item.Kind.rexDown:
                return rexActionWidget(b, "Move host down", "Later in rex.hosts",
                    rexActionId(RexAction.down, it.rexHost), focused, opt);
            case Item.Kind.rexTest:
                return rexActionWidget(b, "Test connection", "Connect once and report",
                    rexActionId(RexAction.test, it.rexHost), focused, opt);
            case Item.Kind.section:
                break;
        }
        return sections.row(b, *pane, it.si, focused, opt, sectionHits);
    }

    private uint bindingWidget(ref Builder b, size_t i, bool focused, in SectionsOptions opt)
        @safe
    {
        const row = &bindings[i];
        const path = pathLabel(row.path, leader);
        string sub = text(row.scope_, " scope");
        if (row.changed && row.defaultPath.length)
            sub ~= " · default " ~ row.defaultPath;
        const name = TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.body);
        TextSpan[] title = [TextSpan(text: row.label, slot: Slot.textPrimary, textStyle: name)];
        if (row.changed)
            title ~= TextSpan(text: " ●", slot: Slot.accentPrimary, textStyle: name);
        const left = b.add(Widget(kind: WidgetKind.column, children: [
            b.add(Widget(kind: WidgetKind.rich, spans: title)),
            b.add(Widget(kind: WidgetKind.text, text: sub, slot: Slot.muted,
                textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.caption)))],
            width: SizeSpec.grow(), clipX: true));
        const chip = b.add(Widget(kind: WidgetKind.panel, children: [b.add(Widget(
            kind: WidgetKind.text, text: path, slot: Slot.code, textStyle: TextStyle(fontRole: FontRole.uiMono, typeStep: TypeStep.body)))],
            padding: Insets(0, 1, 0, 1), slot: Slot.surfaceRaised, paintBackground: true,
            decoration: Decoration(borderRadius: 4)));
        const edit = b.add(Widget(kind: WidgetKind.panel, children: [b.add(Widget(
            kind: WidgetKind.text, text: "✎", slot: Slot.textPrimary, textStyle: TextStyle(fontRole: FontRole.uiMono, typeStep: TypeStep.body)))],
            padding: Insets(0, 1, 0, 1), hitId: bindingEditHits[i],
            height: opt.targetRows > 1 ? SizeSpec.fixed(opt.targetRows) : SizeSpec.fit_,
            alignY: Align.center));
        foreach (p; [chip, edit])
            b.nodes[p].width = SizeSpec(SizeSpec.Kind.fit, 0, naturalCells(b, p));
        const main = b.add(Widget(kind: WidgetKind.row, children: [left, chip, edit], gap: 1,
            width: SizeSpec.grow(),
            height: SizeSpec(SizeSpec.Kind.fit, 0, opt.targetRows > 1 ? opt.targetRows : 0),
            alignY: Align.center, hitId: bindingHits[i]));
        uint[] kids = [main];
        if (capture.open && captureRow == i)
            kids ~= chordCaptureView(b, capture, leader, captureHits, opt.targetRows, touch);
        const capturing = capture.open && captureRow == i;
        return b.add(Widget(kind: WidgetKind.column, children: kids, gap: capturing ? 1 : 0,
            width: SizeSpec.grow(), padding: Insets(0, 1, capturing ? 1 : 0, 2),
            slot: focused || capturing ? Slot.selection : Slot.inherit,
            paintBackground: focused || capturing,
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets(0, 0, 1, 0),
                borderSlot: Slot.border)));
    }

    private static ptrdiff_t hostIndex(string path) @safe pure nothrow @nogc
    {
        enum prefix = "rex.hosts[";
        if (path.length <= prefix.length || path[0 .. prefix.length] != prefix)
            return -1;
        const last = path.length - 1;
        if (path[last] != ']')
            return -1;
        ptrdiff_t idx;
        foreach (c; path[prefix.length .. last])
        {
            if (c < '0' || c > '9' || idx > 1000)
                return -1;
            idx = idx * 10 + (c - '0');
        }
        return idx;
    }

    private size_t rexActionId(RexAction action, size_t host) const @safe pure nothrow @nogc
    {
        if (action == RexAction.add)
            return rexActionHits[0];
        const slot = 1 + host * 4 + (cast(size_t) action - 1);
        return rexActionHits[slot];
    }

    private uint rexActionWidget(ref Builder b, string label, string detail, size_t hitId,
        bool focused, in SectionsOptions opt) @safe
    {
        const name = TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.body);
        TextSpan[] spans = [TextSpan(text: label, slot: Slot.textPrimary, textStyle: name)];
        if (detail.length)
            spans ~= TextSpan(text: "  " ~ detail, slot: Slot.muted,
                textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.caption));
        const row = b.add(Widget(kind: WidgetKind.rich, spans: spans, width: SizeSpec.grow()));
        return b.add(Widget(kind: WidgetKind.panel, children: [row], width: SizeSpec.grow(),
            padding: Insets(0, 1, 0, 1), hitId: hitId,
            height: opt.targetRows > 1 ? SizeSpec.fixed(opt.targetRows) : SizeSpec.fit_,
            slot: focused ? Slot.selection : Slot.inherit, paintBackground: focused,
            decoration: Decoration(borderStyle: BorderStyle.solid,
                borderWidth: Insets(0, 0, 1, 0), borderSlot: Slot.border)));
    }

    private void rexActionActivate(size_t slot) @system
    {
        if (slot == 0)
        {
            rexAddHost();
            return;
        }
        const host = (slot - 1) / 4;
        const action = cast(RexAction)(1 + (slot - 1) % 4);
        final switch (action)
        {
            case RexAction.add:
                break;
            case RexAction.delete:
                rexDeleteHost(host);
                break;
            case RexAction.up:
                rexMoveHost(host, -1);
                break;
            case RexAction.down:
                rexMoveHost(host, 1);
                break;
            case RexAction.test:
                rexTestHost(host);
                break;
        }
    }

    private void rexAddHost() @system
    {
        auto hosts = store.resolved.rex.hosts.dup;
        size_t n = hosts.length + 1;
        string id;
        bool used;
        do
        {
            used = false;
            id = text("host-", n);
            foreach (h; hosts)
                if (h.id == id)
                {
                    used = true;
                    break;
                }
            if (used)
                n++;
        }
        while (used);
        RexHostConfig host;
        host.id = id;
        host.label = "Rex host";
        hosts ~= host;
        levels ~= text("rex.hosts[", hosts.length - 1, "]");
        commitHosts(hosts);
    }

    private void rexDeleteHost(size_t index) @system
    {
        auto hosts = store.resolved.rex.hosts;
        if (index >= hosts.length)
            return;
        auto next = hosts[0 .. index].dup ~ hosts[index + 1 .. $];
        if (levels.length && hostIndex(levels[$ - 1]) == cast(ptrdiff_t) index)
            popLevel();
        commitHosts(next);
    }

    private void rexMoveHost(size_t index, int delta) @system
    {
        auto hosts = store.resolved.rex.hosts.dup;
        const target = cast(long) index + delta;
        if (target < 0 || target >= cast(long) hosts.length)
            return;
        const to = cast(size_t) target;
        auto tmp = hosts[index];
        hosts[index] = hosts[to];
        hosts[to] = tmp;
        if (levels.length && hostIndex(levels[$ - 1]) == cast(ptrdiff_t) index)
            levels[$ - 1] = text("rex.hosts[", to, "]");
        commitHosts(hosts);
    }

    private void rexTestHost(size_t index) @system
    {
        auto hosts = store.resolved.rex.hosts;
        if (index >= hosts.length)
            return;
        const endpointText = hosts[index].endpoint;
        auto ep = RexEndpoint.parse(endpointText);
        if (ep.hasError)
        {
            showToast("✗ " ~ ep.error.toString, false, false);
            stale = true;
            return;
        }
        auto job = new RexTestJob;
        job.page = this;
        job.endpoint = ep.value;
        job.endpointText = ep.value.toString;
        job.label = hosts[index].label;
        job.versionText = rexVersionText;
        job.desk = rexDesk;
        if (ep.value.scheme == RexScheme.ssh)
        {
            import rex_setup : rexCatalogSpecs;

            const id = hosts[index].id.length ? hosts[index].id : job.endpointText;
            foreach (spec; rexCatalogSpecs(store.resolved, rexVersionText))
                if (spec.id == id)
                    job.endpoint = spec.endpoint;
        }
        cast(void) RexLoop.common.start(&job.run, (RexError e) => job.report("✗ " ~ e.toString));
        showToast("Testing " ~ (job.label.length ? job.label : endpointText) ~ "…", false, false);
        stale = true;
    }

    private void commitHosts(RexHostConfig[] hosts) @system
    {
        auto draft = pane.fileDraft;
        draft.rex.hosts = hosts;
        store.resolved.rex.hosts = hosts;
        const err = store.save(draft, ["rex.hosts"]);
        pane.fileDraft.rex.hosts = hosts;
        pane.refresh();
        if (err is null)
        {
            if (applyFn !is null)
                applyFn(TerminalApply.rex);
            showToast("✓ Rex hosts saved", false, false);
        }
        else
            showToast("✗ not saved: " ~ err, false, false);
        stale = true;
    }

    /// Writes the approved SSH key of a saved host, which the page may hold unsaved
    /// edits of. False when it has no such host.
    bool pinRexHost(string hostId, string fingerprint) @system
    {
        import settings_store : setRexHostKey;

        auto config = TerminalConfig.init;
        config.rex.hosts = store.resolved.rex.hosts;
        if (!setRexHostKey(config, hostId, fingerprint))
            return false;
        commitHosts(config.rex.hosts);
        return true;
    }

    private void pollRexTest() @system
    {
        int seq;
        string message;
        {
            auto g = rexTestLock.guard();
            seq = rexTestSeq;
            message = rexTestMessage;
        }
        if (seq != rexTestSeen)
        {
            rexTestSeen = seq;
            showToast(message, false, false);
            stale = true;
        }
    }

    private uint titleBar(ref Builder b, in SurfaceContext ctx) @safe
    {
        string title = "Settings";
        foreach (p; levels)
            if (auto n = pane.nodeAt(p))
                title ~= " › " ~ sentenceCase(n.label);
        // The pages' one header (`page_kit.header`): the same Back tile,
        // margins and title as the logs and About.
        return header(b, title, ctx, controls[SettingsControl.back]);
    }

    private uint filterRow(ref Builder b, in SurfaceContext ctx) @trusted
    {
        const q = pane.tv.filterQuery.idup;
        TextSpan[] spans = [TextSpan(text: iconText(ActionIcon.search) ~ " ", slot: Slot.muted, textStyle: TextStyle(fontRole: FontRole.uiMono, typeStep: TypeStep.body))];
        if (q.length)
            spans ~= TextSpan(text: q, slot: Slot.textPrimary, textStyle: TextStyle(fontRole: FontRole.uiMono, typeStep: TypeStep.body));
        else if (!pane.tv.searching)
            spans ~= TextSpan(text: "Filter · e.g. colour, exit, keys", slot: Slot.muted,
                textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.body));
        if (pane.tv.searching)
            spans ~= TextSpan(text: "▏", slot: Slot.caret);
        if (pane.tree.filterError.length)
            spans ~= TextSpan(text: "  ⚠ " ~ pane.tree.filterError, slot: Slot.error,
                textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.caption));
        uint[] kids = [b.add(Widget(kind: WidgetKind.rich, spans: spans, width: SizeSpec.grow(),
            clipX: true))];
        if (q.length || pane.tv.searching)
            kids ~= b.add(Widget(kind: WidgetKind.text, text: " ✕ ", slot: Slot.muted,
                textStyle: TextStyle(fontRole: FontRole.uiMono, typeStep: TypeStep.body), hitId: controls[SettingsControl.filterClear]));
        const fieldRows = ctx.targetRows > 1 ? ctx.targetRows : 1;
        const field = b.add(Widget(kind: WidgetKind.row, children: kids,
            width: SizeSpec.grow(),
            height: SizeSpec.fixed(fieldRows),
            alignY: Align.center, padding: Insets(0, 1, 0, 1), hitId: controls[SettingsControl.filter],
            slot: Slot.surfaceSunken, paintBackground: true,
            decoration: Decoration(borderStyle: BorderStyle.solid, borderWidth: Insets.all(1),
                borderSlot: pane.tv.searching ? Slot.accentPrimary : Slot.border,
                borderRadius: 6)));
        return b.add(Widget(kind: WidgetKind.column, children: [field],
            width: SizeSpec.grow(), height: SizeSpec.fixed(fieldRows + (touch ? 2 : 0)),
            padding: Insets(touch ? 1 : 0, 1, touch ? 1 : 0, 1)));
    }

    private uint toastLayer(ref Builder b, int w, int h, int targetRows) @safe
    {
        uint[] kids = [b.add(Widget(kind: WidgetKind.text, text: toast.text,
            slot: Slot.textPrimary, width: SizeSpec.grow(), clipX: true, textStyle: TextStyle(fontRole: FontRole.ui, typeStep: TypeStep.body)))];
        if (toast.undo || toast.keysUndo)
            kids ~= b.add(Widget(kind: WidgetKind.text, text: "↶ UNDO", slot: Slot.textPrimary,
                textStyle: TextStyle(bold: true, fontRole: FontRole.ui, typeStep: TypeStep.label),
                hitId: controls[SettingsControl.undo], padding: Insets(0, 1, 0, 1)));
        const bar = b.add(Widget(kind: WidgetKind.row, children: kids, gap: 1,
            width: SizeSpec.grow(), height: SizeSpec.fixed(targetRows > 1 ? targetRows : 1),
            alignY: Align.center, padding: Insets(0, 1, 0, 1), slot: Slot.chromeAccent,
            paintBackground: true, decoration: Decoration(borderRadius: 8)));
        return b.add(Widget(kind: WidgetKind.column, children: [bar],
            width: SizeSpec.fixed(w), height: SizeSpec.fixed(h), alignY: Align.end,
            padding: Insets(0, 1, 1, 1)));
    }

    // ── acting ──────────────────────────────────────────────────────────────

    private bool close() @system
    {
        note(sections.cancel(*pane));
        pane.close();
        closed = true;
        return true;
    }

    private void popLevel() @safe
    {
        cast(void) sections.back();
        scrollBody.motion.jumpTo(0, scrollBody.limit);
    }

    private void toggleFold(string path) @safe
    {
        sections.toggleFold(path);
    }

    private void moveFocus(int by) @safe
    {
        if (!items.length)
            return;
        long f = cast(long) focus + by;
        if (f < 0)
            f = 0;
        if (f >= cast(long) items.length)
            f = items.length - 1;
        focus = cast(size_t) f;
        focusMoved = true;
    }

    private void focusOnBinding(size_t row) @safe
    {
        foreach (i, ref it; items)
            if (it.kind == Item.Kind.binding && it.binding == row)
                focus = i;
    }

    /// The focused row's leaf node, or null.
    private const(PropertyNode)* focusedLeaf() @trusted
    {
        if (focus >= items.length || items[focus].kind != Item.Kind.section)
            return null;
        const si = items[focus].si;
        if (si.kind != SectionItem.Kind.leaf)
            return null;
        return &pane.tree.data.nodes[si.node].value;
    }

    /// Enter (or a tap on the row): what the row is for.
    private void primary() @system
    {
        if (focus >= items.length)
            return;
        auto it = items[focus];
        final switch (it.kind)
        {
            case Item.Kind.keysHeader:
                toggleFold(keysPath);
                return;
            case Item.Kind.binding:
                startCapture(it.binding);
                return;
            case Item.Kind.rexAdd:
                rexAddHost();
                return;
            case Item.Kind.rexDelete:
                rexDeleteHost(it.rexHost);
                return;
            case Item.Kind.rexUp:
                rexMoveHost(it.rexHost, -1);
                return;
            case Item.Kind.rexDown:
                rexMoveHost(it.rexHost, 1);
                return;
            case Item.Kind.rexTest:
                rexTestHost(it.rexHost);
                return;
            case Item.Kind.section:
                break;
        }
        rowPrimary(it.si.node, false);
    }

    /// A row's primary action; `tap` is a pointer on the row itself.
    private void rowPrimary(uint node, bool tap) @system
    {
        const n = &pane.tree.data.nodes[node].value;
        foreach (i, ref it; items)
            if (it.kind == Item.Kind.section && it.si.node == node)
                focus = i;
        bool header;
        foreach (ref it; items)
            header |= it.kind == Item.Kind.section && it.si.node == node
                && it.si.kind == SectionItem.Kind.header;
        const depth = levels.length;
        note(sections.activate(*pane, node, SectionPart.row, opts, header, tap));
        if (levels.length != depth)
            scrollBody.motion.jumpTo(0, scrollBody.limit);
        wantsKeyboard |= touch && sections.wantsKeyboard;
        sections.wantsKeyboard = false;
    }

    /// `←`/`→`: a stepper's ±, the previous or next choice, a toggle.
    private void stepFocused(int dir) @system
    {
        if (auto n = focusedLeaf())
            if (n.editable && (n.kind == LeafKind.integral || n.kind == LeafKind.floating
                || n.kind == LeafKind.enumeration || n.kind == LeafKind.boolean))
                note(pane.stepAt(n.path, dir));
    }

    private void sectionPart(uint node, uint part) @system
    {
        if (node >= pane.tree.data.nodes.length)
            return;
        if (part == SectionPart.row || part == SectionPart.open)
            rowPrimary(node, true);
        else
            note(sections.activate(*pane, node, part, opts));
    }

    /// A pane result: apply what it obliges, and say so in the toast.
    private void note(SettingsResult r) @system
    {
        if (r.apply && applyFn !is null)
            applyFn(r.apply);
        if (r.kind == SettingsResult.Kind.saved || pane.toast.kind == SettingsToast.Kind.failed)
            sayCommitted();
    }

    private void sayCommitted() @system
    {
        if (pane.toast.kind == SettingsToast.Kind.failed)
        {
            showToast("✗ not saved: " ~ pane.toast.message, false, false);
            return;
        }
        const n = pane.nodeAt(pane.lastCommitted);
        if (n is null)
        {
            showToast("✓ Saved", pane.toast.offersUndo, false);
            return;
        }
        showToast(text("✓ ", sentenceCase(n.label), " ", shownValue(*n), " · saved"),
            pane.toast.offersUndo, false);
    }

    private static string shownValue(ref const PropertyNode n) @safe
    {
        switch (n.kind)
        {
            case LeafKind.boolean:
                return n.badge == "true" ? "on" : "off";
            case LeafKind.enumeration:
                foreach (i, c; n.choices)
                    if (c == n.badge)
                        return choiceLabel(n, i);
                return n.badge;
            case LeafKind.text:
                return unquoted(n.badge);
            default:
                return n.badge;
        }
    }

    private void showToast(string t, bool undo, bool keysUndo) @safe
    {
        toast = Toast(t, undo, keysUndo, MonoTime.currTime + 6.seconds);
    }

    private void undo() @system
    {
        if (toast.keysUndo && keysUndo.length)
        {
            const prev = keysUndo[$ - 1];
            keysUndo = keysUndo[0 .. $ - 1];
            writeKeys((() @trusted => cast(KeysConfig) prev)(), "✓ Binding restored", false);
            return;
        }
        note(pane.undoLast());
        if (pane.toast.kind == SettingsToast.Kind.saved)
            showToast("↶ Undone · saved", pane.edits.undo.length > 0, false);
    }

    // ── the capture (`TSP8`) ────────────────────────────────────────────────

    private void startCapture(size_t row) @safe
    {
        if (row >= bindings.length)
            return;
        captureRow = row;
        capture.begin(bindings[row].path.length);
        focusMoved = true;
    }

    private string reservedReason(in Chord c) @safe
    {
        if (captureRow < bindings.length && bindings[captureRow].scope_ == TermScope.prompt)
            return null; // the exit prompt's Ctrl+C: no program to send it to
        return isReserved(c)
            ? pathLabel([c]) ~ " belongs to the program — Ctrl+C, Ctrl+Z, Ctrl+S, Ctrl+Q "
                ~ "and Ctrl+\\ are reserved (KBD3)"
            : null;
    }

    /// What `path` does now in the captured row's scope.
    private CaptureConflict conflictOf(in Chord[] path) @safe
    {
        if (captureRow >= bindings.length)
            return CaptureConflict.init;
        const target = &bindings[captureRow];
        string[] ignored;
        const table = terminalBindings(leader,
            (() @trusted => cast(KeysConfig) store.resolved.keys)(), ignored);
        foreach (ref b; table)
        {
            if (b.scope_ != target.scope_)
                continue;
            const rp = b.path[0 .. b.depth];
            const n = rp.length < path.length ? rp.length : path.length;
            if (!samePath(rp[0 .. n], path[0 .. n]))
                continue;
            if (rp.length == path.length)
            {
                if (b.group.length)
                    return CaptureConflict(pathLabel(path, leader) ~ " opens the "
                        ~ b.group ~ " keys", false, true);
                if (b.cmd == target.cmd && samePath(rp, target.path))
                    continue; // itself
                return CaptureConflict(b.desc);
            }
            if (rp.length > path.length)
                return CaptureConflict(pathLabel(path, leader) ~ " opens other keys", false,
                    true);
            if (!b.group.length)
                return CaptureConflict(pathLabel(rp, leader) ~ " already runs “"
                    ~ b.desc ~ "”", true);
        }
        return CaptureConflict.init;
    }

    private void captureButton(CaptureHit h) @system
    {
        final switch (h)
        {
            case CaptureHit.cancel:
                capture.cancel();
                break;
            case CaptureHit.both:
                capture.resolve(CaptureResolution.both);
                break;
            case CaptureHit.swap:
                capture.resolve(CaptureResolution.swap);
                break;
            case CaptureHit.done:
                cast(void) capture.finish((in Chord[] p) => conflictOf(p));
                break;
        }
        settleCapture(capture.phase);
    }

    private void settleCapture(CapturePhase ph) @system
    {
        if (ph == CapturePhase.cancelled)
        {
            capture.reset();
            captureRow = size_t.max;
            return;
        }
        if (ph != CapturePhase.done || captureRow >= bindings.length)
            return;
        const row = bindings[captureRow];
        const path = capture.path.dup;
        // The command the path ran, for a swap.
        TermCommand displaced;
        foreach (ref b; bindings)
            if (b.scope_ == row.scope_ && samePath(b.path, path))
                displaced = b.cmd;
        const how = capture.resolution;
        capture.reset();
        captureRow = size_t.max;
        keysUndo ~= copyKeys((() @trusted => cast(KeysConfig) store.resolved.keys)());
        const keys = rebind((() @trusted => cast(KeysConfig) store.resolved.keys)(), row,
            path, how, displaced, leader);
        writeKeys((() @trusted => cast(KeysConfig) keys)(),
            text("✓ ", row.label, " → ", pathLabel(path, leader), " · saved"), true);
    }

    private void writeKeys(KeysConfig keys, string said, bool undoable) @system
    {
        const failure = store.bindKeys(*pane, keys);
        bindings = bindingRows(store.resolved, leader);
        if (applyFn !is null)
            applyFn(TerminalApply.keys);
        if (failure.length)
            showToast("✗ not saved: " ~ failure, false, false);
        else
            showToast(said, false, undoable && keysUndo.length > 0);
    }
}

/// One host's connection test (`TRX11`), run off the frame loop.
private final class RexTestJob
{
    SettingsPage page;
    RexEndpoint endpoint;
    string endpointText;
    string label;
    string versionText;
    RexSshDesk desk;

    void run(ref RexClient client) @system
    {
        auto r = RexControl.connect(client, endpoint, label, versionText, null, 3000, desk: desk);
        if (r.hasError)
            return report("✗ " ~ r.error.toString);
        r.value.close();
        report("✓ Connected to " ~ endpointText);
    }

    void report(string message) @system
    {
        auto g = page.rexTestLock.guard();
        page.rexTestSeq++;
        page.rexTestMessage = message;
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// What every embedder applies the same way.
// ─────────────────────────────────────────────────────────────────────────────

/**
The part of a live apply (`TCF8`) every embedder shares: the host's chrome
settings and exit policy, and every pane's protocol policy and scrollback.
Colours, the font, the key table and the extra keys are the embedder's.
*/
void applyToWorkspace(H)(ref H host, TerminalConfig c)
{
    import cli : protocolPolicyFrom;

    host.onExit = c.behaviour.onExit;
    host.rexCloseConfirm = c.rex.workspace.closeConfirm;
    host.labels = c.ui.buttonLabels;
    host.overlayStyle = c.ui.overlayStyle;
    host.tabsOpener = c.ui.tabsOpener;
    host.paneChrome = c.ui.paneChrome;
    host.notificationsConfig = c.notifications;
    host.setProgramStatus(c.programStatus);
    host.rexActivity = c.rex.activity;
    host.rexShowsActivity = c.rex.workspace.showActivity;
    host.rexCopiesSelection = c.rex.terminal.copyOnSelection;
    host.viewerLineNumbers = c.viewer.lineNumbers;
    host.viewerCodeLineNumbers = c.viewer.codeLineNumbers;
    const policy = protocolPolicyFrom(c);
    const limit = c.behaviour.scrollback < 0 ? size_t.max : cast(size_t) c.behaviour.scrollback;
    foreach (id, tv; host.pool)
    {
        tv.opts.policy = policy;
        tv.setProgramStatusEnabled(c.programStatus.enabled);
        tv.opts.scrollbackLimit = limit;
    }
    host.refreshActivities();
    host.invalidate();
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    import std.path : buildPath;

    import sparkles.input.events : Mods;
    import sparkles.test_utils.tmpfs : TmpFS;

    import settings_load : loadTerminalConfig;

    /// The file with its layout whitespace gone.
    private string squeezed(string file) @safe
    {
        import std.algorithm.iteration : joiner, map;
        import std.array : replace;
        import std.conv : to;
        import std.file : readText;
        import std.string : lineSplitter, strip;

        return readText(file).lineSplitter.map!strip.joiner.to!string.replace(`": `, `":`);
    }

    private const(char)[] allText(in WidgetTree t) @safe
    {
        const(char)[] s;
        foreach (ref n; t.nodes)
        {
            s ~= n.text;
            s ~= "\n";
            foreach (ref sp; n.spans)
                s ~= sp.text;
        }
        return s;
    }

    private final class PageFixture
    {
        string file;
        TerminalSettingsStore* store;
        SettingsPage page;
        uint applied;
        HitRegistry hits; // the frames the page is built in

        this(string dir) @system
        {
            file = buildPath(dir, "config.json");
            store = new TerminalSettingsStore;
            *store = TerminalSettingsStore.from(loadTerminalConfig(file, null));
        }

        void open() @system
        {
            page = new SettingsPage(store, (uint m) { applied |= m; });
        }
    }

    private SurfaceContext phone() @safe
    {
        import sparkles.ui.geometry : Rect;

        SurfaceContext c = {area: Rect(0, 0, 450, 1600), cellW: 10, cellH: 20, targetRows: 3,
            input: touchPointer};
        return c;
    }

    /// The hit id of the first target whose id decodes to `path`'s `part`.
    private size_t hitFor(SettingsPage p, string path, uint part) @system
    {
        foreach (i, ref nd; p.pane.tree.data.nodes)
            if (nd.value.path == path)
                return sectionHit(p.sectionHits, cast(uint) i, part);
        assert(false, path);
    }
}

@("settings_page.build.sectionsInDeclarationOrderAllExpanded")
@system unittest
{
    import std.algorithm.searching : canFind, countUntil;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    const tree = f.page.build(phone(), 45, f.hits);
    const shown = allText(tree);
    // `TSP7`: every section open, in the struct's order, keys in place.
    const order = ["APPEARANCE", "KEYBOARD", "WHEN A PROGRAM EXITS", "LINKS", "PASTE",
        "CLIPBOARD", "NOTIFICATIONS", "KEY GUIDE", "INTERFACE", "OPENING FILES", "KEYS"];
    ptrdiff_t at = -1;
    foreach (h; order)
    {
        const i = shown.countUntil("▾ " ~ h);
        assert(i > at, h);
        at = i;
    }
    // Leaves carry their descriptions and controls; a scheme is a drill-in.
    assert(shown.canFind("Follow system") && shown.canFind("Switch between the dark"));
    assert(tree.nodes.canFind!(n => n.decoration.inkFill), "a toggle switch's knob");
    assert(shown.canFind("Split right") && shown.canFind("␣ p v"));
}

@("settings_page.activate.controlsCommitApplyAndSave")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.file : exists, readText;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    cast(void) f.page.build(phone(), 45, f.hits);

    // The stepper: one tap, one committed, saved, applied edit.
    f.page.activate(hitFor(f.page, "appearance.font.size", SectionPart.inc));
    assert(f.store.resolved.appearance.font.size == 14);
    assert(f.applied & TerminalApply.font);
    assert(f.file.exists && squeezed(f.file).canFind(`"size":14`), squeezed(f.file));
    // The toast names it and offers Undo; Undo is the tree's history.
    const toasted = allText(f.page.build(phone(), 45, f.hits));
    assert(toasted.canFind("✓ Size 14 · saved") && toasted.canFind("UNDO"));
    f.page.activate(f.page.controls[SettingsControl.undo]);
    assert(f.store.resolved.appearance.font.size == 13);

    // A segment, then the per-row reset.
    f.page.activate(hitFor(f.page, "extraKeys.visible", SectionPart.choice0 + 2));
    assert(f.store.resolved.extraKeys.visible == f.store.resolved.extraKeys.visible.never);
    assert(f.applied & TerminalApply.extraKeys);
    cast(void) f.page.build(phone(), 45, f.hits);
    f.page.activate(hitFor(f.page, "extraKeys.visible", SectionPart.reset));
    assert(f.store.resolved.extraKeys.visible == f.store.resolved.extraKeys.visible.automatic);
    // On a phone a three-member enum that fits is a segmented control (G3).
    // Its segment is a target of its own, as drawn.
    cast(void) f.page.build(phone(), 45, f.hits);
    f.page.activate(hitFor(f.page, "extraKeys.visible", SectionPart.choice0 + 1));
    assert(f.store.resolved.extraKeys.visible == f.store.resolved.extraKeys.visible.always);
    cast(void) f.page.build(phone(), 45, f.hits);
    f.page.activate(hitFor(f.page, "extraKeys.visible", SectionPart.reset));

    // A dropdown opens in place; a choice commits and closes it.
    f.page.activate(hitFor(f.page, "behaviour.onExit", SectionPart.open));
    assert(allText(f.page.build(phone(), 45, f.hits)).canFind("✓ prompt on failure"));
    f.page.activate(hitFor(f.page, "behaviour.onExit", SectionPart.choice0 + 3));
    assert(f.store.resolved.behaviour.onExit == f.store.resolved.behaviour.onExit.hold);
    assert(f.applied & TerminalApply.behaviour);
}

/// `INP29`, `INP31`: a setting's text field shows the I-beam, its controls
/// the hand, as the filter and the page's own controls do.
@("settings_page.affordanceOf.aTextFieldIsTextAControlIsAControl")
@system unittest
{
    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    cast(void) f.page.build(phone(), 45, f.hits);
    assert(f.page.affordanceOf(hitFor(f.page, "appearance.font.family", SectionPart.open))
        == Affordance.text, "a text field");
    assert(f.page.affordanceOf(hitFor(f.page, "appearance.font.size", SectionPart.inc))
        == Affordance.activate, "a stepper");
    assert(f.page.affordanceOf(f.page.controls[SettingsControl.filter]) == Affordance.text);
    assert(f.page.affordanceOf(f.page.controls[SettingsControl.undo]) == Affordance.activate);
}

@("settings_page.activate.drillInAndBackPopTheLevel")
@system unittest
{
    import std.algorithm.searching : canFind;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    cast(void) f.page.build(phone(), 45, f.hits);
    f.page.activate(hitFor(f.page, "appearance.colors.dark", SectionPart.row));
    const level = allText(f.page.build(phone(), 45, f.hits));
    assert(level.canFind("Settings › Dark") && level.canFind("#cdd6f4"));
    // Back pops the level; it does not close the page.
    assert(f.page.key(KeyEvent(Key.back)));
    assert(!allText(f.page.build(phone(), 45, f.hits)).canFind("Settings › Dark"));
    // At the top, Back is declined — the table's `dismiss` closes the page.
    assert(!f.page.key(KeyEvent(Key.back)));
    f.page.cancel();
    assert(f.page.closed);
}

@("settings_page.capture.rebindsWritesTheOverlayAndUndoes")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.file : readText;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    cast(void) f.page.build(phone(), 45, f.hits);
    size_t row = size_t.max;
    foreach (i, ref b; f.page.bindings)
        if (b.cmd == TermCommand.splitDown)
            row = i;
    assert(row != size_t.max);

    // A reserved key is refused with the reason; the capture keeps listening.
    f.page.activate(f.page.bindingHits[row]);
    assert(f.page.key(KeyEvent(Key.char_, 'c', Mods(ctrl: true))));
    assert(f.page.capture.refusal.canFind("reserved"));
    // A three-key path: each key in turn; `␣ p` then `d`.
    const leader = KeyEvent(Key.char_, ' ', Mods(ctrl: true, shift: true));
    assert(f.page.key(leader) && f.page.key(KeyEvent(Key.char_, 'p'))
        && f.page.key(KeyEvent(Key.char_, 'd')));
    assert(!f.page.capture.open, "a free path settles at once");
    assert(f.applied & TerminalApply.keys);
    assert(squeezed(f.file).canFind(`"space p d":"splitDown"`), squeezed(f.file));
    assert(squeezed(f.file).canFind(`"space p s":null`));

    // A bound chord asks; Swap trades the two.
    size_t right = size_t.max;
    foreach (i, ref b; f.page.bindings)
        if (b.cmd == TermCommand.splitRight)
            right = i;
    f.page.activate(f.page.bindingHits[right]);
    assert(f.page.key(leader) && f.page.key(KeyEvent(Key.char_, 'p'))
        && f.page.key(KeyEvent(Key.char_, 'd')));
    assert(f.page.capture.phase == CapturePhase.conflict);
    assert(f.page.capture.conflict == "split down");
    f.page.activate(f.page.captureHits[CaptureHit.swap]);
    const text_ = squeezed(f.file);
    assert(text_.canFind(`"space p d":"splitRight"`) && text_.canFind(`"space p v":"splitDown"`),
        text_);

    // Esc cancels a capture rather than binding Esc.
    f.page.activate(f.page.bindingHits[right]);
    assert(f.page.key(KeyEvent(Key.escape)) && !f.page.capture.open);

    // The toast's Undo puts the overlay back.
    f.page.undo();
    assert(squeezed(f.file).canFind(`"space p d":"splitDown"`));
}

@("settings_page.build.idlePageReusesItsTree")
@system unittest
{
    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    auto a = f.page.build(phone(), 45, f.hits);
    auto b = f.page.build(phone(), 45, f.hits);
    assert(a.nodes is b.nodes, "nothing changed: the same tree");
    cast(void) f.page.key(KeyEvent(key: Key.down, action: KeyAction.release));
    assert(f.page.build(phone(), 45, f.hits).nodes is b.nodes, "a release changes no rows");
    assert(f.page.build(phone(), 44, f.hits).nodes !is b.nodes, "another width rebuilds");
    b = f.page.build(phone(), 44, f.hits);
    cast(void) f.page.key(KeyEvent(key: Key.down, action: KeyAction.press));
    assert(f.page.build(phone(), 44, f.hits).nodes !is b.nodes, "input rebuilds");
}

/// The shared slider previews live, saves once on release and cancels on focus loss.
@("settings_page.pointer.sharedSliderPreviewCommitAndCancel")
@system unittest
{
    import std.file : exists;
    import sparkles.input.events : PointerAction, PointerButton;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    auto ctx = phone();
    ctx.input = mousePointer;
    cast(void) f.page.build(ctx, 80, f.hits);
    f.page.activate(hitFor(f.page, "appearance.font", SectionPart.row));
    const tree = f.page.build(ctx, 80, f.hits);
    const frames = layout(tree, Constraints(maxW: 80, maxH: 80));
    const hit = hitFor(f.page, "appearance.font.size", SectionPart.slider);
    uint track = uint.max;
    foreach (i, ref const n; tree.nodes)
        if (n.hitId == hit)
            track = cast(uint) i;
    assert(track != uint.max, "the font size uses the shared slider");
    const r = frames[track].rect;
    const start = Point(r.x + r.width / 2, r.y);
    const before = f.store.resolved.appearance.font.size;
    assert(f.page.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: start), tree, frames));
    assert(f.store.resolved.appearance.font.size != before);
    assert(f.applied & TerminalApply.font);
    assert(!f.file.exists, "previews do not save");
    assert(f.page.pointer(PointerEvent(action: PointerAction.release,
        button: PointerButton.left, pos: Point(r.x + r.width + 20, r.y)), tree, frames));
    assert(f.store.resolved.appearance.font.size == 72 && f.file.exists);
    assert(f.page.pane.edits.undo.length == 1, "one history entry for the whole drag");
    f.page.activate(f.page.controls[SettingsControl.undo]);
    assert(f.store.resolved.appearance.font.size == before);

    assert(f.page.pointer(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: start), tree, frames));
    f.page.cancelPointer();
    assert(f.store.resolved.appearance.font.size == before);
    assert(!f.page.sections.drag.active);
}
@("settings_page.scroll.reusesMeasurementsAndMatchesFullLayout")
@system unittest
{
    import chrome : chromeLayout;
    import sparkles.ui.state : hoverTargets;
    import surfaces : placeOne;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    auto ctx = phone();
    const first = placeOne(f.page, ctx, f.hits);
    const measured = f.page.measured;
    const port = f.page.viewport;
    const row = first.tree.nodes[port].children[0];
    const y = first.frames[row].rect.y;
    foreach (delta; [3.25f, 4.75f, -2.5f])
    {
        f.hits.beginFrame();
        ctx.subject.origin.y++; // the cursor behind the page moved
        f.page.scroll(WheelEvent(fdy: delta, precise: true));
        const layer = placeOne(f.page, ctx, f.hits);
        assert(f.page.measured is measured);
        assert(layer.frames[row].rect.y < y);
        const fresh = chromeLayout(layer.tree, Constraints(maxW: 45, maxH: 80));
        assert(layer.frames == fresh);
        assert(layer.hits == hoverTargets(layer.tree, fresh));
    }
    assert(first.frames[row].rect.y == y && first.tree.nodes[port].childOffset.y == 0);
    ctx.area.size.width -= ctx.cellW;
    cast(void) placeOne(f.page, ctx, f.hits);
    assert(f.page.measured !is measured);
}

@("settings_page.rexHosts.addMoveDeleteAndSave")
@system unittest
{
    import std.algorithm.searching : canFind;
    import std.file : exists;

    auto fs = TmpFS.create();
    auto f = new PageFixture(fs.dir);
    f.open();
    cast(void) f.page.build(phone(), 45, f.hits);
    f.page.levels = ["rex", "rex.hosts"];
    f.page.rexAddHost();
    assert(f.store.resolved.rex.hosts.length == 1);
    assert(f.store.resolved.rex.hosts[0].id == "host-1");
    assert(f.page.levels[$ - 1] == "rex.hosts[0]");
    assert(f.file.exists && squeezed(f.file).canFind(`"hosts"`), squeezed(f.file));

    f.page.levels = ["rex", "rex.hosts"];
    f.page.rexAddHost();
    assert(f.store.resolved.rex.hosts.length == 2);
    assert(f.page.levels[$ - 1] == "rex.hosts[1]");
    f.page.rexMoveHost(1, -1);
    assert(f.store.resolved.rex.hosts[0].id == "host-2");
    assert(f.page.levels[$ - 1] == "rex.hosts[0]");
    f.page.rexDeleteHost(0);
    assert(f.store.resolved.rex.hosts.length == 1 && f.store.resolved.rex.hosts[0].id == "host-1");
    assert(f.page.levels[$ - 1] == "rex.hosts");
    assert(f.applied & TerminalApply.rex);
}
