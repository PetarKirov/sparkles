/**
The key guide by touch (`TKM6`, mockup K3): the commands under the leader as
tappable rows, the path as breadcrumbs, the recently used commands, and a
search across every command at the bottom, within thumb reach.

It reads the same table the keys resolve against (`KeyRouter.table`), so a
row does what its key does: a group row descends, a command row runs and
closes the guide. The breadcrumbs — `←`, `leader`, the groups below it —
are tappable; Back and `Esc` pop one level, closing at the root.

A surface (`surfaces.Surface`) shown as a sheet above the extra keys. A level
or a result list taller than the room left (`TPG19`: a soft keyboard up, a
long group) scrolls in a viewport of a fixed height — the room, whatever the
position — between cells, with the overlay bar at its right (`SCV12`,
`SCV13`); a drag or the wheel scrolls it (`Scrollable`).
*/
module touch_guide;

import sparkles.ui.glyphs : ActionIcon, iconText;
import sparkles.input.events : Key, KeyEvent, WheelEvent;
import sparkles.ui.geometry : SizeSpec;
import sparkles.ui.style : Slot;
import sparkles.ui.widget : Align, Builder, Widget, WidgetKind, WidgetTree;

import chrome : band, label, row, uiLabel;
import page_kit : adoptContext, barSpec, hitBlock, PageClipboard, presentBar, QueryField, ScrollBody,
    scrollSeconds, searchRow;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.editor.keys : editorBinds, windowTarget;
import keymap : Binding, Chord, KeyCommand, TermCommand, TermContext;
import surfaces : Pasteable, Placement, PointerAffordances, Scrollable, Surface, SurfaceContext;
import sparkles.ui.pointer_affordance : Affordance;

/// The guide's own controls, by their index in its `"terminal.guide"` block.
private enum GuideControl : ubyte
{
    back,   /// the ← chip
    search, /// the search row
}

/// The guide's hit keys (`INP27`): its controls; the breadcrumbs by depth;
/// the Recent chips; a level's rows and the search's results, as listed.
private enum HitKey controlsKey = HitKey("terminal.guide");
/// ditto
private enum HitKey crumbsKey = HitKey("terminal.guide.crumbs");
/// ditto
private enum HitKey recentKey = HitKey("terminal.guide.recent");
/// ditto
private enum HitKey rowsKey = HitKey("terminal.guide.rows");
/// ditto
private enum HitKey resultsKey = HitKey("terminal.guide.results");

/// The commands run from the guide most recently, newest first (shared by
/// every guide opened in this run).
private KeyCommand[] recent;

/// The touch key guide.
final class TouchGuide : Surface, Scrollable, Pasteable, PointerAffordances
{
    private immutable(Binding)[] table;
    private TermContext ctx;
    private Chord[] path; // the levels entered, the leader first
    private void delegate(KeyCommand) run;
    private QueryField queryField; // the search, typed straight in (`EDU4`)

    /// Copy and paste for the search (`EDY5`).
    void clipboard(PageClipboard c) @safe pure nothrow => queryField.clipboard(c);
    private string query() const @safe pure nothrow @nogc => queryField.text;
    private Binding[] shown; // the rows built, for the hits
    private KeyCommand[] found; // the search results
    private ScrollBody list; // the list's scroll and bar
    private size_t builtDepth, builtQuery; // what `list`'s position belongs to
    // The blocks the last build numbered its targets from.
    private HitBlock controls, crumbHits, recentHits, rowHits, resultHits;
    private enum unknownRoom = int.max; // no area to fit: show every row

    /// A tap on the search field: the embedder brings up a keyboard to type
    /// into it (the phone's soft keyboard, which opening the guide hid).
    void delegate() @system onSearch;

    /// Opens at `root` (the leader's chord) over `table`; `run` executes a
    /// chosen command.
    this(immutable(Binding)[] table, TermContext ctx, Chord root,
        void delegate(KeyCommand) run) @safe pure nothrow
    {
        this.table = table;
        this.ctx = ctx;
        this.path = [root];
        this.run = run;
    }

    WidgetTree build(in SurfaceContext sctx, int cols, ref HitRegistry hits) @safe
    {
        controls = hits.block(controlsKey, GuideControl.max + 1);
        crumbHits = hits.block(crumbsKey, path.length);
        recentHits = rowHits = resultHits = HitBlock.init;
        Builder b;
        uint[] lines;
        lines ~= crumbs(b, sctx);
        shown.length = 0;
        found.length = 0;
        // Another level or another query starts at its top.
        if (path.length != builtDepth || query.length != builtQuery)
            list.motion.jumpTo(0, 0);
        builtDepth = path.length;
        builtQuery = query.length;

        // The rows left for the list: the area less the top border, the
        // breadcrumbs, the Recent row, and the search field with the cell
        // below it (`TPG19`).
        const per = sctx.targetRows > 1 ? sctx.targetRows : 1;
        const areaRows = sctx.cellH > 0 ? sctx.area.height / sctx.cellH : 0;
        const showRecent = !query.length && recent.length;
        const room = areaRows > 0
            ? areaRows - 1 - per - (showRecent ? per : 0) - per - 1 : unknownRoom;

        adoptContext(list, sctx);
        uint port, bar;
        if (query.length)
            lines ~= viewport(b, searchResults(b, sctx, hits), room, per, port, bar);
        else
        {
            lines ~= viewport(b, levelRows(b, sctx, hits), room, per, port, bar);
            if (showRecent)
            {
                recentHits = hits.block(recentKey, recent.length);
                uint[] chips = [uiLabel(b, "Recent", Slot.muted)];
                foreach (i, c; recent)
                    chips ~= chip(b, sctx, iconOf(c.cmd), descOf(c), recentHits[i]);
                lines ~= b.add(Widget(kind: WidgetKind.row, children: chips, gap: 1,
                    alignY: Align.center));
            }
        }
        // The logs' search row (`TPG8`), a tap on it bringing up the keyboard.
        lines ~= searchRow(b, query.idup, query.length > 0, "Search all commands",
            controls[GuideControl.search], sctx.targetRows, inBand: true);
        auto tree = b.finish(band(b, lines));
        // The position, now that the list's extent is known.
        import sparkles.ui.components.chrome : fracByte;

        if (list.motion.pos > list.limit)
            list.motion.jumpTo(list.limit, list.limit);
        tree.nodes[port].childOffset.y = cast(int) list.motion.whole;
        tree.nodes[port].childOffsetFracY = list.motion.frac;
        with (tree.nodes[bar])
        {
            barContent = list.content;
            barViewport = list.viewport;
            barOffset = list.motion.whole;
            barOffsetFrac = fracByte(list.motion.frac);
        }
        presentBar(tree.nodes[bar], list);
        return tree;
    }

    Placement placement() const @safe => Placement.sheet;

    /// `PointerAffordances` (`INP29`): the search row is text to type in;
    /// the rows, chips and crumbs are controls.
    Affordance affordanceOf(size_t id) const @safe
        => id != 0 && id == controls[GuideControl.search] ? Affordance.text : Affordance.activate;

    /// `Scrollable`: a drag follows, the wheel eases (`SCV12`).
    void scroll(in WheelEvent w) @system
    {
        list.scroll(w, scrollSeconds());
    }

    /// ditto
    bool animate(float dt) @system => list.animate(dt);

    /// ditto
    ScrollBody* scrolling() @safe return => &list;

    /**
    `items` (each `per` rows tall) in a viewport `room` rows tall, or as tall
    as they are when they fit. The height depends on the items and the room
    alone — never on the position — so the sheet holds still while its list
    scrolls; the overlay bar takes the column at its right.
    */
    private uint viewport(ref Builder b, uint[] items, int room, int per,
        out uint port, out uint bar) @safe
    {
        import sparkles.ui.components.chrome : scrollbar;

        const rows = cast(int) items.length * per;
        const view = room == unknownRoom || rows <= room ? rows
            : (room > per ? room : per);
        list.content = rows;
        list.viewport = view;
        port = b.add(Widget(kind: WidgetKind.column, children: items,
            width: SizeSpec.grow(), height: SizeSpec.fixed(view), clipX: true, clipY: true));
        bar = scrollbar(b, barSpec(list), view);
        list.barNode = bar;
        return b.add(Widget(kind: WidgetKind.row, children: [port, bar],
            width: SizeSpec.grow(), height: SizeSpec.fixed(view)));
    }

    bool activate(size_t id) @system
    {
        size_t i;
        if (controls.indexOf(id, i))
            final switch (cast(GuideControl) i)
            {
                case GuideControl.search:
                    if (onSearch !is null)
                        onSearch();
                    return false;
                case GuideControl.back:
                    return pop();
            }
        if (crumbHits.indexOf(id, i) && i < path.length)
        {
            path.length = i + 1;
            return false;
        }
        if (recentHits.indexOf(id, i) && i < recent.length)
            return execute(recent[i]);
        if (resultHits.indexOf(id, i) && i < found.length)
            return execute(found[i]);
        if (rowHits.indexOf(id, i) && i < shown.length)
        {
            const r = shown[i];
            if (r.group.length || r.cmd == TermCommand.none)
            {
                path ~= r.path[path.length];
                return false;
            }
            return execute(KeyCommand(r.cmd, r.arg));
        }
        return false;
    }

    bool confirm() @system
    {
        if (query.length && found.length)
            return execute(found[0]);
        return false;
    }

    void cancel() @system {}

    bool key(in KeyEvent k) @system
    {
        import sparkles.input.events : KeyAction;

        // A desktop key arrives pressed and released: acting on the release
        // too climbed two levels an Escape and erased two letters a Backspace.
        if (k.action == KeyAction.release)
            return k.key == Key.escape || k.key == Key.back || k.key == Key.backspace
                || k.key == Key.char_;
        if ((k.mods.ctrl || k.mods.alt || k.mods.super_) && !editorBinds(k, windowTarget))
            return false;
        switch (k.key)
        {
            case Key.escape:
            case Key.back:
                // One level up; at the root the overlay rows close the guide.
                if (query.length)
                {
                    queryField.clear();
                    return true;
                }
                if (path.length > 1)
                {
                    path.length--;
                    return true;
                }
                return false;
            case Key.enter:
                return false; // the overlay's: it confirms the row
            default:
                // The query's editor: typing, Backspace, words and kills.
                return queryField.key(k).handled;
        }
    }

    /// A paste into the search (`EDI4`).
    bool paste(scope const(char)[] text) @system
    {
        cast(void) queryField.paste(text);
        return true;
    }

    /// The path, as the user would type it: `␣ p v`.
    string pathText() const @safe
    {
        string s;
        foreach (i, c; path)
            s ~= (i ? " " : "") ~ chordText(c, i == 0);
        return s;
    }

    private bool pop() @safe pure nothrow
    {
        if (path.length > 1)
        {
            path.length--;
            return false;
        }
        return true; // at the root: close
    }

    private bool execute(KeyCommand c) @system
    {
        import std.algorithm.mutation : remove;
        import std.algorithm.searching : countUntil;

        const at = recent.countUntil(c);
        if (at >= 0)
            recent = recent.remove(at);
        recent = c ~ recent;
        if (recent.length > 3)
            recent.length = 3;
        run(c);
        return true;
    }

    /// What the guide's rows call `c` ("split right"), not its config name
    /// (`splitRight`) — the Recent chips repeat a row the user tapped.
    private string descOf(KeyCommand c) const @safe pure nothrow
    {
        foreach (ref r; table)
            if (r.cmd == c.cmd && r.desc.length)
                return r.desc;
        return nameOf(c.cmd);
    }

    private uint crumbs(ref Builder b, in SurfaceContext sctx) @safe
    {
        uint[] parts = [chip(b, sctx, "←", null, controls[GuideControl.back])];
        foreach (i, c; path)
        {
            if (i)
                parts ~= label(b, "›", Slot.muted);
            parts ~= chip(b, sctx, null, i == 0 ? "leader" : groupName(i),
                crumbHits[i], current: i + 1 == path.length);
        }
        return b.add(Widget(kind: WidgetKind.row, children: parts, gap: 1,
            alignY: Align.center));
    }

    private uint[] levelRows(ref Builder b, in SurfaceContext sctx, ref HitRegistry hits) @safe
    {
        import sparkles.base.buffer : SharedBuffer;
        import keymap : bindingsAt;

        SharedBuffer!(Binding, 64) rows;
        (() @trusted => bindingsAt(rows, table, ctx, path))();
        rowHits = hitBlock(hits, rowsKey, rows.length);
        uint[] lines;
        foreach (ref r; rows[])
        {
            const isGroup = r.group.length || r.depth > path.length + 1;
            const key = chordText(r.path[path.length], false);
            const name = isGroup ? "+" ~ (r.group.length ? r.group : "more") : r.desc;
            lines ~= entry(b, sctx, key, isGroup ? "›" : iconOf(r.cmd), name, null,
                rowHits[shown.length]);
            shown ~= r;
        }
        if (!lines.length)
            lines ~= uiLabel(b, "Nothing here.", Slot.muted);
        return lines;
    }

    private uint[] searchResults(ref Builder b, in SurfaceContext sctx, ref HitRegistry registry) @safe
    {
        import std.algorithm.sorting : sort;

        import tab_tree : fuzzyScore;

        // Ranked by `sparkles:fuzzy` over the description and the command's
        // name, best first; ties keep the table's order.
        static struct Hit
        {
            size_t row;
            long score;
        }

        Hit[] hits;
        bool[TermCommand] seen;
        foreach (i, ref r; table)
        {
            if (r.cmd == TermCommand.none || r.group.length || (r.cmd in seen) !is null)
                continue;
            const sd = fuzzyScore(query, r.desc), sn = fuzzyScore(query, nameOf(r.cmd));
            if (!sd && !sn)
                continue;
            seen[r.cmd] = true;
            hits ~= Hit(i, sd > sn ? sd : sn);
        }
        hits.sort!((a, b) => a.score > b.score || a.score == b.score && a.row < b.row);

        resultHits = hitBlock(registry, resultsKey, hits.length);
        uint[] lines;
        foreach (hit; hits)
        {
            const r = table[hit.row];
            string keys;
            foreach (i; 0 .. r.depth)
                keys ~= (i ? " " : "") ~ chordText(r.path[i], r.path[i] == path[0]);
            lines ~= entry(b, sctx, null, iconOf(r.cmd), r.desc, keys, resultHits[found.length]);
            found ~= KeyCommand(r.cmd, r.arg);
        }
        if (!lines.length)
            lines ~= uiLabel(b, "No command matches.", Slot.muted);
        return lines;
    }

    private string groupName(size_t depth) const @safe
    {
        foreach (ref r; table)
            if (r.group.length && r.depth == depth + 1)
            {
                bool same = true;
                foreach (i; 0 .. depth + 1)
                    same &= r.path[i] == path[i];
                if (same)
                    return r.group;
            }
        return chordText(path[depth], false);
    }

    private uint entry(ref Builder b, in SurfaceContext sctx, string key, string icon,
        string name, string where, size_t hit) @safe
    {
        uint[] parts;
        if (key.length)
            parts ~= label(b, key, Slot.accentPrimary, bold: true);
        parts ~= label(b, icon, Slot.muted);
        parts ~= uiLabel(b, name, Slot.textPrimary);
        if (where.length)
            parts ~= label(b, where, Slot.muted);
        return b.add(Widget(kind: WidgetKind.row, children: parts, gap: 1,
            width: SizeSpec.grow(),
            height: sctx.targetRows > 1 ? SizeSpec.fixed(sctx.targetRows) : SizeSpec.fit_,
            alignY: Align.center, hitId: hit));
    }

    // A chip: `icon` in the cell font, which carries every icon, and `text` in
    // the interface face; either may be empty.
    private uint chip(ref Builder b, in SurfaceContext sctx, string icon, string text,
        size_t hit, bool current = false) @safe
    {
        import sparkles.ui.geometry : Insets;
        import sparkles.ui.style : BorderStyle, Decoration;

        // An icon alone (the ← back) is as wide as it is tall: three cells
        // were a 26 dp target on a phone.
        const square = text.length || sctx.cellW <= 0 || sctx.targetRows <= 1 ? 0
            : (sctx.targetRows * sctx.cellH + sctx.cellW - 1) / sctx.cellW;
        return b.add(Widget(kind: WidgetKind.panel,
            children: [chipContent(b, icon, text, current)],
            padding: Insets(0, 1, 0, 1),
            width: square ? SizeSpec.fixed(square) : SizeSpec.fit_,
            height: sctx.targetRows > 1 ? SizeSpec.fixed(sctx.targetRows) : SizeSpec.fit_,
            hitId: hit, slot: Slot.surfaceRaised, paintBackground: true,
            alignY: Align.center,
            decoration: Decoration(borderRadius: 16, drawHeight: 32)));
    }

    private static uint chipContent(ref Builder b, string icon, string text, bool current) @safe
    {
        const slot = current ? Slot.accentPrimary : Slot.textPrimary;
        uint[] parts;
        if (icon.length)
            parts ~= label(b, icon, slot, bold: current);
        if (text.length)
            parts ~= uiLabel(b, text, slot, bold: current);
        if (parts.length == 1)
        {
            b.nodes[parts[0]].alignX = Align.center;
            b.nodes[parts[0]].width = SizeSpec.grow();
            return parts[0];
        }
        return b.add(Widget(kind: WidgetKind.row, children: parts, gap: 1,
            alignY: Align.center));
    }
}

/// A chord as the guide shows it: `v`, `Ctrl+Shift+T`; the leader as `␣`.
private string chordText(in Chord c, bool isLeader) @safe
{
    import sparkles.input.events : unparseChord;

    if (isLeader)
        return "␣";
    if (c.chEnd)
    {
        import std.conv : text;

        return text(c.ch, "-", c.chEnd);
    }
    return unparseChord(c);
}

/// A command's name for the Recent chips.
private string nameOf(TermCommand c) @safe pure nothrow
{
    import keymap : commandName;

    return commandName(c);
}

/// A command's icon (K3).
string iconOf(TermCommand c) @safe pure nothrow @nogc
{
    switch (c)
    {
        case TermCommand.splitRight: return "◫";
        case TermCommand.splitDown: return "⬓";
        case TermCommand.zoomPane: return "⤢";
        case TermCommand.closePane, TermCommand.closeTab: return "×";
        case TermCommand.focusLeft, TermCommand.focusRight, TermCommand.focusUp,
            TermCommand.focusDown: return "✥";
        case TermCommand.resizeLeft, TermCommand.resizeRight, TermCommand.resizeUp,
            TermCommand.resizeDown: return "⇔";
        case TermCommand.newTab: return "＋";
        case TermCommand.tabTree: return "☰";
        case TermCommand.sessions: return "▤";
        case TermCommand.goToTab: return "#";
        case TermCommand.copy: return iconText(ActionIcon.copy);
        case TermCommand.paste: return iconText(ActionIcon.paste);
        case TermCommand.toggleExtraKeys: return iconText(ActionIcon.keyboard);
        case TermCommand.showGuide: return iconText(ActionIcon.help);
        case TermCommand.openAbout: return iconText(ActionIcon.about);
        case TermCommand.openLogs: return iconText(ActionIcon.logs);
        case TermCommand.openNotifications: return iconText(ActionIcon.notifications);
        case TermCommand.openActivity: return "◐";
        case TermCommand.showCredits: return iconText(ActionIcon.credits);
        case TermCommand.openSettings: return iconText(ActionIcon.settings);
        default: return "·";
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    import keymap : defaultLeader, KeysConfig, leaderChord, terminalBindings;

    private KeyCommand[] ran;

    private TouchGuide guide() @safe
    {
        string[] w;
        const leader = leaderChord(defaultLeader, w);
        ran = null;
        recent = null;
        return new TouchGuide(terminalBindings(leader, KeysConfig.init, w), TermContext.init,
            leader, (KeyCommand c) { ran ~= c; });
    }

    private const(char)[][] texts(in WidgetTree t) @safe
    {
        const(char)[][] r;
        foreach (ref n; t.nodes)
            if (n.text.length)
                r ~= n.text;
        return r;
    }

    private size_t hitOf(TouchGuide g, string name) @system
    {
        import chrome : place, Place;

        HitRegistry hits;
        auto l = place(g.build(SurfaceContext.init, 60, hits), 60, 30, 0, 0, 1, 1, Place.top);
        foreach (ref t; l.hits)
            foreach (ref n; l.tree.nodes)
                if (n.hitId == t.hitId)
                    foreach (c; n.children)
                        if (l.tree.nodes[c].text == name)
                            return t.hitId;
        return 0;
    }
}

@("touch_guide.descendRunAndBack")
@system unittest
{
    import std.algorithm.searching : canFind;

    auto g = guide();
    HitRegistry hits;
    assert(g.pathText == "␣");
    auto shown = texts(g.build(SurfaceContext.init, 60, hits));
    assert(shown.canFind("+pane") && shown.canFind("+tab"), "the leader's groups");

    // Tap `+pane`: one level down; the crumb names it.
    assert(!g.activate(hitOf(g, "+pane")));
    assert(g.pathText == "␣ p");
    shown = texts(g.build(SurfaceContext.init, 60, hits));
    assert(shown.canFind("split right") && shown.canFind("pane"));

    // Tap `split right`: it runs and the guide closes.
    assert(g.activate(hitOf(g, "split right")));
    assert(ran.length == 1 && ran[0].cmd == TermCommand.splitRight);
    const recentShown = texts(g.build(SurfaceContext.init, 60, hits));
    assert(recentShown.canFind("◫") && recentShown.canFind("split right"),
        "a Recent chip, described");

    // Back pops a level; at the root it declines (the overlay row closes).
    assert(g.key(KeyEvent(Key.back)));
    assert(g.pathText == "␣");
    assert(!g.key(KeyEvent(Key.back)));
}

@("touch_guide.searchAcrossLevels")
@system unittest
{
    import std.algorithm.searching : canFind;

    auto g = guide();
    HitRegistry hits;
    foreach (dchar c; "zoom")
        assert(g.key(KeyEvent(Key.char_, c)));
    const shown = texts(g.build(SurfaceContext.init, 60, hits));
    assert(shown.canFind("zoom") && shown.canFind("␣ p z"), "the full key path");
    assert(g.confirm() && ran[0].cmd == TermCommand.zoomPane);
}

@("touch_guide.clusterBackspaceAndInvalidScalar")
@system unittest
{
    auto g = guide();
    HitRegistry hits;
    assert(g.key(KeyEvent(Key.char_, '\U0001F469')));
    assert(g.key(KeyEvent(Key.char_, '\u200D')));
    assert(g.key(KeyEvent(Key.char_, '\U0001F4BB')));
    assert(!g.key(KeyEvent(Key.char_, cast(dchar) 0x110000)));
    assert(g.query == "\U0001F469\u200D\U0001F4BB");
    assert(g.key(KeyEvent(Key.backspace)));
    assert(g.query == "");
}

@("touch_guide.searchIsFuzzyAndRanked")
@system unittest
{
    // Not a substring of anything: "sprt" finds "split right" by its letters,
    // ranked first, and Enter runs the best match.
    auto g = guide();
    HitRegistry hits;
    foreach (dchar c; "sprt")
        assert(g.key(KeyEvent(Key.char_, c)));
    cast(void) g.build(SurfaceContext.init, 60, hits);
    assert(g.confirm() && ran[$ - 1].cmd == TermCommand.splitRight);
}

@("touch_guide.aTallLevelScrollsInsteadOfOverlapping")
@system unittest
{
    import std.algorithm.searching : canFind;
    import sparkles.ui.geometry : Rect;

    import chrome : place, Place;

    // The pane group (12 commands) in a 14-row area, two rows a command: it
    // cannot all show, and nothing may be drawn over anything else (`TPG19`).
    auto g = guide();
    HitRegistry hits;
    assert(!g.activate(hitOf(g, "+pane")));
    SurfaceContext ctx = {area: Rect(0, 0, 60, 14), cellW: 1, cellH: 1, targetRows: 2};

    auto layout() => place(g.build(ctx, 60, hits), 60, 14, 0, 0, 1, 1, Place.bottom);

    // What is laid out: the texts under each placed target (a row cut from
    // the window is built, but never placed).
    const(char)[][] targets(L)(in L l)
    {
        const(char)[][] r;
        foreach (ref t; l.hits)
            foreach (ref n; l.tree.nodes)
                if (n.hitId == t.hitId)
                    foreach (c; n.children)
                        r ~= l.tree.nodes[c].text;
        return r;
    }

    auto l = layout();
    assert(l.bounds.height <= 14, "the sheet stays within its area");
    foreach (i, ref a; l.hits)
        foreach (ref c; l.hits[i + 1 .. $])
            assert(a.rect.y + a.rect.height <= c.rect.y || c.rect.y + c.rect.height <= a.rect.y
                || a.rect.x + a.rect.width <= c.rect.x || c.rect.x + c.rect.width <= a.rect.x,
                "two targets overlap");
    auto shown = targets(l);
    assert(shown.canFind("split right") && !shown.canFind("close pane"));
    const height = l.bounds.height;

    // A drag scrolls it between rows; the sheet holds its height throughout.
    g.scroll(WheelEvent(fdy: 1.5f, precise: true));
    auto mid = layout();
    assert(mid.bounds.height == height, "the sheet holds still while its list scrolls");
    bool half;
    foreach (ref n; mid.tree.nodes)
        half |= n.childOffset.y == 1 && n.childOffsetFracY == 0.5f;
    assert(half, "a row and a half down, painted between cells");

    // To the end: the last command shows, the first no longer does.
    g.scroll(WheelEvent(fdy: 100, precise: true));
    auto end = layout();
    assert(end.bounds.height == height);
    shown = targets(end);
    assert(shown.canFind("close pane") && !shown.canFind("split right"));
}
