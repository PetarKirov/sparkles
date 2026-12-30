/**
The global tree: local tabs and panes, and every configured Rex host's sessions,
windows and panes, in one searchable tree. It reuses the tree widget and fuzzy
ranking of the tab tree (`TSS12`).
*/
module global_tree;

import sparkles.base.text.grapheme : visibleWidth;
import sparkles.input.events : Key, KeyAction, KeyEvent, WheelEvent;
import sparkles.ui.components.dock : PaneId;
import sparkles.ui.hit_ids : HitBlock, HitKey, HitRegistry;
import sparkles.ui.components.tree_view : collapseOrUp, TreeViewState;
import sparkles.ui.components.tree_widget : flatten, TreeData, TreeGlyphs, treeView;
import sparkles.ui.style : FontRole, Slot, TextStyle, TypeStep;
import sparkles.ui.geometry : SizeSpec;
import sparkles.ui.widget : Align, Builder, Widget, WidgetKind, WidgetTree;

import chrome : band, uiLabel;
import page_kit : fitCells, hitBlock, PageClipboard, QueryField, ScrollBody, scrollSeconds,
    scrollViewport, searchRow, settleViewport;
import sparkles.ui.editor.keys : editorBinds, windowTarget;
import surfaces : Pasteable, Placement, Scrollable, Surface, SurfaceContext;
import tab_tree : fuzzyScore;

/// What one global-tree row names.
enum GlobalNodeKind : ubyte
{
    localRoot,
    localTab,
    localPane,
    host,
    session,
    window,
    pane,
}

/// One node of the global tree.
struct GlobalNode
{
    GlobalNodeKind kind;
    string title;
    string icon;
    string badge;
    string searchText;
    bool current;
    bool focused;
    bool failed;
    bool unread;
    size_t tabIndex;
    PaneId paneId;
    string hostId;
    string sessionId;
    string windowId;
    string blockId;
    GlobalNode[] children;
}

private enum HitKey controlsKey = HitKey("terminal.global-tree");
private enum HitKey rowsKey = HitKey("terminal.global-tree.rows");

private enum TreeControl : ubyte
{
    newTab,
    search,
}

private struct TreeNode
{
    string label;
    string icon;
    string badge;
    Slot slot = Slot.textPrimary;
    Slot badgeSlot = Slot.muted;
    TextStyle textStyle;
    bool expandable;
    GlobalNode value;
    ulong key;
    int depth;
}

private ulong mixHash(ulong h, string s) @safe pure nothrow @nogc
{
    foreach (char c; s)
    {
        h ^= cast(ubyte) c;
        h *= 1099511628211UL;
    }
    h ^= 0xff;
    h *= 1099511628211UL;
    return h;
}

private ulong nodeKey(const ref GlobalNode n) @safe pure nothrow @nogc
{
    final switch (n.kind)
    {
        case GlobalNodeKind.localRoot:
            return 1;
        case GlobalNodeKind.localTab:
            return (2UL << 32) | cast(ulong) n.tabIndex;
        case GlobalNodeKind.localPane:
            return cast(ulong) n.paneId;
        case GlobalNodeKind.host:
        case GlobalNodeKind.session:
        case GlobalNodeKind.window:
        case GlobalNodeKind.pane:
            break;
    }
    ulong h = 14695981039346656037UL;
    const kind = n.kind == GlobalNodeKind.host ? "h"
        : n.kind == GlobalNodeKind.session ? "s"
        : n.kind == GlobalNodeKind.window ? "w" : "p";
    h = mixHash(h, kind);
    h = mixHash(h, n.hostId);
    h = mixHash(h, n.sessionId);
    h = mixHash(h, n.windowId);
    h = mixHash(h, n.blockId);
    return h | (1UL << 63);
}

private bool nodeHasActive(const ref GlobalNode n) @safe
{
    if (n.current || n.focused)
        return true;
    foreach (ref c; n.children)
        if (nodeHasActive(c))
            return true;
    return false;
}

/// The global tree surface.
final class GlobalTree : Surface, Scrollable, Pasteable
{
    private GlobalNode[] delegate() snapshot;
    private void delegate(GlobalNode node) pick;
    private void delegate() newTab;
    private QueryField queryField;
    private TreeData!TreeNode data;
    private TreeViewState!ulong tv;
    private ScrollBody body;
    private ulong selectedKey;
    private bool seeded;
    private bool reveal;
    private bool bestMatch;
    private int per = 1;
    private HitBlock controls, rowHits;

    this(GlobalNode[] delegate() snapshot, void delegate(GlobalNode node) pick,
        void delegate() newTab = null) @safe pure nothrow
    {
        this.snapshot = snapshot;
        this.pick = pick;
        this.newTab = newTab;
        tv.height = int.max / 2;
    }

    /// Copy and paste for the search (`EDY5`).
    void clipboard(PageClipboard c) @safe pure nothrow => queryField.clipboard(c);
    private string query() const @safe pure nothrow @nogc => queryField.text;

    WidgetTree build(in SurfaceContext ctx, int cols, ref HitRegistry hits) @safe
    {
        rebuild(cols);
        controls = hits.block(controlsKey, TreeControl.max + 1);
        rowHits = hitBlock(hits, rowsKey, data.nodes.length);
        body.touch = ctx.touch;
        body.wide = ctx.touch && ctx.wideBars;
        per = ctx.targetRows > 1 ? ctx.targetRows : 1;

        Builder b;
        uint[] lines;
        if (!ctx.touch)
        {
            lines ~= b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1)));
            lines ~= searchField(b, ctx);
        }

        const list = tv.rows.length ? rowsView(b)
            : uiLabel(b, "No host, session or pane matches.", Slot.muted);
        const content = tv.rows.length ? cast(int) tv.rows.length * per : 1;

        const showNew = newTab !is null && !query.length;
        const areaRows = ctx.cellH > 0 && ctx.panelArea.height > 0
            ? ctx.panelArea.height / ctx.cellH : 0;
        const full = ctx.panelFull && areaRows > 0;
        const room = areaRows > 0
            ? areaRows - 1 - per - 1 - (ctx.touch ? 0 : 1) - (showNew ? per + 1 : 0) : content;
        const port = content < room ? content : room;
        const v = scrollViewport(b, list, port > 1 ? port : 1, body, clipX: false);
        lines ~= v.view;
        if (showNew)
        {
            lines ~= b.add(Widget(kind: WidgetKind.column, height: SizeSpec.fixed(1)));
            lines ~= b.add(Widget(kind: WidgetKind.row,
                children: [uiLabel(b, "+ New tab", Slot.accentPrimary)],
                width: SizeSpec.grow(), height: SizeSpec.fixed(per),
                alignY: Align.center, hitId: controls[TreeControl.newTab]));
        }
        if (full)
            lines ~= b.add(Widget(kind: WidgetKind.column, height: SizeSpec.grow()));
        if (ctx.touch)
            lines ~= searchField(b, ctx);
        const root = band(b, lines);
        if (full)
        {
            b.nodes[root].height = SizeSpec.fixed(areaRows);
            b.nodes[b.nodes[root].children[0]].height = SizeSpec.grow();
        }
        auto tree = b.finish(root);
        const sel = tv.sel * per;
        settleViewport(tree, v, content, body, reveal ? sel : -1, sel + per);
        reveal = false;
        return tree;
    }

    private uint rowsView(ref Builder b) @safe
    {
        TreeGlyphs glyphs;
        glyphs.leaf = "  ";
        const column = treeView(b, data, tv.rows, &isOpenNode, tv.selectedNode, glyphs,
            hits: rowHits);
        auto rows = b.nodes[column].children.dup;
        foreach (ref child; rows)
        {
            b.nodes[child].spans = b.nodes[child].spans[1 .. $];
            const hit = b.nodes[child].hitId;
            const selected = b.nodes[child].paintBackground;
            const states = b.nodes[child].states;
            b.nodes[child].paintBackground = false;
            b.nodes[child].width = SizeSpec.grow();
            b.nodes[child].stretch = false;
            child = b.add(Widget(kind: WidgetKind.panel, children: [child],
                width: SizeSpec.grow(), height: SizeSpec.fixed(per), alignY: Align.center,
                hitId: hit, paintBackground: selected, states: states));
        }
        b.nodes[column].children = rows;
        b.nodes[column].width = SizeSpec.grow();
        return column;
    }

    private bool isOpenNode(uint n) @safe
        => query.length > 0 || tv.open.isOpen(data.nodes[n].value.key);

    private void seedOpen(GlobalNode[] nodes) @safe
    {
        foreach (ref n; nodes)
        {
            if (n.children.length && nodeHasActive(n))
                tv.open = tv.open.opened(nodeKey(n));
            seedOpen(n.children);
        }
    }

    private ulong selectionOf(GlobalNode[] nodes) @safe
    {
        foreach (ref n; nodes)
        {
            if (n.focused)
                return nodeKey(n);
            if (n.children.length)
            {
                const k = selectionOf(n.children);
                if (k)
                    return k;
            }
            if (n.current)
                return nodeKey(n);
        }
        return 0;
    }

    private static struct RankedNode
    {
        GlobalNode node;
        long score;
    }

    private RankedNode[] filterRanked(GlobalNode[] nodes, string q) @trusted
    {
        RankedNode[] kept;
        foreach (ref n; nodes)
        {
            const own = score(n.title ~ " " ~ n.badge ~ " " ~ n.searchText);
            GlobalNode copy = n;
            long best = own;
            if (own == 0)
            {
                auto kids = filterRanked(n.children, q);
                if (kids.length == 0)
                    continue;
                GlobalNode[] childNodes;
                best = 0;
                foreach (ref k; kids)
                {
                    childNodes ~= k.node;
                    if (k.score > best)
                        best = k.score;
                }
                copy.children = childNodes;
            }
            kept ~= RankedNode(copy, best);
        }
        import std.algorithm.sorting : sort;
        kept.sort!((a, b) => a.score > b.score);
        return kept;
    }

    private GlobalNode[] filterRoots(GlobalNode[] nodes, string q) @trusted
    {
        if (!q.length)
            return nodes.dup;
        auto ranked = filterRanked(nodes, q);
        GlobalNode[] out_;
        foreach (r; ranked)
            out_ ~= r.node;
        return out_;
    }

    private uint addNode(GlobalNode n, uint parent, int depth) @safe
    {
        TreeNode tn;
        tn.label = n.title;
        tn.icon = n.icon ~ " ";
        tn.badge = n.badge;
        tn.slot = n.failed ? Slot.error
            : (n.focused || n.current) ? Slot.accentPrimary : Slot.textPrimary;
        tn.badgeSlot = n.unread ? Slot.warn : Slot.muted;
        tn.textStyle = TextStyle(bold: n.current || n.focused, fontRole: FontRole.ui,
            typeStep: TypeStep.body);
        tn.expandable = n.children.length > 0;
        tn.value = n;
        tn.key = nodeKey(n);
        tn.depth = depth;
        const idx = data.add(tn, parent);
        foreach (ref c; n.children)
            addNode(c, idx, depth + 1);
        return idx;
    }

    private void rebuild(int cols) @trusted
    {
        auto roots = snapshot ? snapshot() : null;
        auto shown = filterRoots(roots, query);
        data = TreeData!TreeNode.init;
        if (!seeded)
        {
            seedOpen(shown);
            selectedKey = selectionOf(shown);
        }
        foreach (ref n; shown)
            addNode(n, uint.max, 0);
        foreach (ref n; data.nodes)
        {
            const room = cols - 3 - 2 - 3 * n.value.depth
                - cast(int) visibleWidth(n.value.icon);
            n.value.label = fitCells(n.value.label, room);
            const left = room - cast(int) visibleWidth(n.value.label) - 1;
            n.value.badge = left >= 4 ? fitCells(n.value.badge, left) : "";
        }
        if (!seeded)
            reveal = true;
        seeded = true;
        tv.rows = flatten(data, &isOpenNode);
        tv.sel = 0;
        if (!bestMatch)
            foreach (i, ref r; tv.rows)
                if (data.nodes[r.node].value.key == selectedKey)
                    tv.sel = cast(long) i;
        bestMatch = false;
        tv.clamp();
        keepSelection();
    }

    private void keepSelection() @safe pure nothrow @nogc
    {
        const n = tv.selectedNode;
        if (n != uint.max)
            selectedKey = data.nodes[n].value.key;
    }

    Placement placement() const @safe => Placement.panel;

    void scroll(in WheelEvent w) @system => body.scroll(w, scrollSeconds());
    bool animate(float dt) @system => body.animate(dt);
    ScrollBody* scrolling() @safe return => &body;

    bool activate(size_t id) @system
    {
        size_t i;
        if (controls.indexOf(id, i))
        {
            if (i != TreeControl.newTab || newTab is null)
                return false;
            newTab();
            return true;
        }
        if (!rowHits.indexOf(id, i) || i >= data.nodes.length)
            return false;
        const node = cast(uint) i;
        foreach (row, ref r; tv.rows)
            if (r.node == node)
                tv.sel = cast(long) row;
        keepSelection();
        auto v = data.nodes[node].value;
        if (v.expandable)
            tv.open = tv.open.toggled(v.key);
        pick(v.value);
        return false;
    }

    bool confirm() @system
    {
        const n = tv.selectedNode;
        if (n == uint.max)
            return false;
        pick(data.nodes[n].value.value);
        return true;
    }

    void cancel() @system {}

    bool key(in KeyEvent k) @system
    {
        if (k.action == KeyAction.release)
            return true;
        switch (k.key)
        {
            case Key.up, Key.down, Key.pageUp, Key.pageDown:
                const page = body.viewport / per > 1 ? body.viewport / per : 1;
                tv.moveSel(k.key == Key.up ? -1 : k.key == Key.down ? 1
                    : k.key == Key.pageUp ? -page : page);
                break;
            case Key.home:
                tv.selHome();
                break;
            case Key.end:
                tv.selEnd();
                break;
            case Key.left:
                if (!query.length)
                {
                    collapseOrUp(tv, data, (uint n) => data.nodes[n].value.key);
                    break;
                }
                goto default;
            case Key.right:
                const n = tv.selectedNode;
                if (!query.length)
                {
                    if (n != uint.max && data.nodes[n].value.expandable)
                    {
                        if (!tv.open.isOpen(data.nodes[n].value.key))
                            tv.open = tv.open.opened(data.nodes[n].value.key);
                        else if (tv.sel + 1 < cast(long) tv.rows.length)
                            tv.moveSel(1);
                    }
                    break;
                }
                goto default;
            default:
                if (k.key == Key.enter || k.key == Key.escape)
                    return false;
                if ((k.mods.ctrl || k.mods.alt || k.mods.super_)
                    && !editorBinds(k, windowTarget))
                    return false;
                const r = queryField.key(k);
                if (!r.handled)
                    return false;
                if (r.changed)
                    bestMatch = true;
                break;
        }
        keepSelection();
        reveal = true;
        return true;
    }

    bool paste(scope const(char)[] text) @system
    {
        if (queryField.paste(text).changed)
        {
            bestMatch = true;
            keepSelection();
            reveal = true;
        }
        return true;
    }

    const(char)[] search() const @safe pure nothrow @nogc => query;

    private long score(const(char)[] text) @safe => fuzzyScore(query, text);

    private uint searchField(ref Builder b, in SurfaceContext ctx) @safe
        => searchRow(b, query.idup, query.length > 0, "Search hosts, sessions, tabs, panes, dirs",
            controls[TreeControl.search], ctx.targetRows, inBand: true);
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    import sparkles.ui.glyphs : ActionIcon, iconText;

    private GlobalNode makeNode(GlobalNodeKind kind, string title, string icon, string badge,
        string searchText, GlobalNode[] children = null) @safe
    {
        GlobalNode n;
        n.kind = kind;
        n.title = title;
        n.icon = icon;
        n.badge = badge;
        n.searchText = searchText;
        n.children = children;
        return n;
    }

    private GlobalNode[] sample() @safe
    {
        GlobalNode zsh = makeNode(GlobalNodeKind.localPane, "zsh", "❯", "~/sparkles",
            "zsh ~/sparkles");
        zsh.focused = true;
        zsh.paneId = 1;
        zsh.tabIndex = 0;
        GlobalNode htop = makeNode(GlobalNodeKind.localPane, "htop", "▤", "pid 8812",
            "htop pid 8812");
        htop.paneId = 2;
        htop.tabIndex = 0;
        GlobalNode tab = makeNode(GlobalNodeKind.localTab, "~/sparkles", "❯", "2 panes",
            "~/sparkles", [zsh, htop]);
        tab.current = true;
        tab.tabIndex = 0;
        GlobalNode nvim = makeNode(GlobalNodeKind.localPane, "nvim spec.md", "≡", "~/docs",
            "nvim spec.md ~/docs");
        nvim.paneId = 3;
        nvim.tabIndex = 1;
        GlobalNode local = makeNode(GlobalNodeKind.localRoot, "Local", "⌂", "active",
            "local workspace native tabs panes", [tab, nvim]);
        local.current = true;

        GlobalNode rpane = makeNode(GlobalNodeKind.pane, "zsh", "❯", "", "block:1 zsh");
        rpane.hostId = "rungen";
        rpane.sessionId = "session:1";
        rpane.windowId = "window:1";
        rpane.blockId = "block:1";
        GlobalNode rlogs = makeNode(GlobalNodeKind.pane, "logs", "▤", "", "block:2 logs");
        rlogs.hostId = "rungen";
        rlogs.sessionId = "session:1";
        rlogs.windowId = "window:1";
        rlogs.blockId = "block:2";
        GlobalNode rwindow = makeNode(GlobalNodeKind.window, "shell", "▭", "2 panes",
            "window:1 shell", [rpane, rlogs]);
        rwindow.hostId = "rungen";
        rwindow.sessionId = "session:1";
        rwindow.windowId = "window:1";
        GlobalNode rsession = makeNode(GlobalNodeKind.session, "Baringa", "▤", "1 window",
            "session:1 Baringa", [rwindow]);
        rsession.hostId = "rungen";
        rsession.sessionId = "session:1";
        GlobalNode host = makeNode(GlobalNodeKind.host, "rungen", "◉", "connected",
            "rungen rungen ws://10.100.0.8:7297", [rsession]);
        host.hostId = "rungen";
        return [local, host];
    }

    private const(char)[][] texts(in WidgetTree t) @safe
    {
        const(char)[][] r;
        foreach (ref n; t.nodes)
        {
            if (n.text.length)
                r ~= n.text;
            foreach (ref s; n.spans)
                if (s.text.length)
                    r ~= s.text;
        }
        return r;
    }

    private uint parentOf(in WidgetTree t, uint child) @safe
    {
        foreach (i, ref n; t.nodes)
            foreach (c; n.children)
                if (c == child)
                    return cast(uint) i;
        return uint.max;
    }

    private size_t hitOf(in WidgetTree t, string label) @safe
    {
        foreach (i, ref n; t.nodes)
        {
            bool match = n.text == label;
            if (!match)
                foreach (ref s; n.spans)
                    if (s.text == label)
                    {
                        match = true;
                        break;
                    }
            if (match)
            {
                uint at = cast(uint) i;
                while (t.nodes[at].hitId == 0)
                {
                    const parent = parentOf(t, at);
                    if (parent == uint.max)
                        break;
                    at = parent;
                }
                return t.nodes[at].hitId;
            }
        }
        assert(false, label);
    }
}

@("global_tree.build.localAndRexNodesPickAndExpand")
@system unittest
{
    import std.algorithm.searching : canFind;

    GlobalNode last;
    bool picked;
    HitRegistry hits;
    auto t = new GlobalTree(() => sample(), (GlobalNode n) {
        last = n;
        picked = true;
    });
    auto built = t.build(SurfaceContext.init, 60, hits);
    auto shown = texts(built);
    assert(shown.canFind("Local") && shown.canFind("~/sparkles"));
    assert(shown.canFind("zsh") && shown.canFind("htop") && shown.canFind("nvim spec.md"));
    assert(shown.canFind("rungen") && !shown.canFind("Baringa"), "closed host hides sessions");
    assert(shown[0] == iconText(ActionIcon.search), "the search field on top on the desktop");

    // A host expands and picks its host node.
    assert(!t.activate(hitOf(built, "rungen")));
    assert(picked && last.kind == GlobalNodeKind.host && last.hostId == "rungen");
    built = t.build(SurfaceContext.init, 60, hits);
    shown = texts(built);
    assert(shown.canFind("Baringa") && !shown.canFind("shell"));

    // A session expands to windows; a window to its panes.
    assert(!t.activate(hitOf(built, "Baringa")));
    assert(last.kind == GlobalNodeKind.session && last.sessionId == "session:1");
    built = t.build(SurfaceContext.init, 60, hits);
    shown = texts(built);
    assert(shown.canFind("shell") && !shown.canFind("logs"));
    assert(!t.activate(hitOf(built, "shell")));
    assert(last.kind == GlobalNodeKind.window && last.windowId == "window:1");
    built = t.build(SurfaceContext.init, 60, hits);
    shown = texts(built);
    assert(shown.canFind("logs"));
    assert(!t.activate(hitOf(built, "logs")));
    assert(last.kind == GlobalNodeKind.pane && last.blockId == "block:2");

    // A local pane carries its tab index and pane id.
    assert(!t.activate(hitOf(built, "nvim spec.md")));
    assert(last.kind == GlobalNodeKind.localPane && last.paneId == 3 && last.tabIndex == 1);
}

@("global_tree.build.newTabRowCallsBack")
@system unittest
{
    import std.algorithm.searching : canFind;

    bool made;
    HitRegistry hits;
    auto t = new GlobalTree(() => sample(), (GlobalNode) {}, () { made = true; });
    auto built = t.build(SurfaceContext.init, 60, hits);
    assert(texts(built).canFind("+ New tab"));
    assert(t.activate(hitOf(built, "+ New tab")));
    assert(made);
}

@("global_tree.key.searchOpensAncestorsAndRanksMatches")
@system unittest
{
    import std.algorithm.searching : canFind;

    GlobalNode last;
    HitRegistry hits;
    auto t = new GlobalTree(() => sample(), (GlobalNode n) { last = n; });
    t.build(SurfaceContext.init, 60, hits);
    foreach (dchar c; "Baringa")
        assert(t.key(KeyEvent(Key.char_, c)));
    const shown = texts(t.build(SurfaceContext.init, 60, hits));
    assert(shown.canFind("rungen") && shown.canFind("Baringa"), "matching ancestors are kept");
    assert(shown.canFind("shell") && shown.canFind("logs"), "matching ancestors open");
    assert(!shown.canFind("htop") && !shown.canFind("Local"), "nonmatching nodes are gone");
    assert(t.confirm());
    assert(last.kind == GlobalNodeKind.host, "the first filtered row is the host ancestor");
}

@("global_tree.key.leftClosesRightOpens")
@system unittest
{
    import std.algorithm.searching : canFind;

    HitRegistry hits;
    auto t = new GlobalTree(() => sample(), (GlobalNode) {});
    t.build(SurfaceContext.init, 60, hits);
    assert(t.key(KeyEvent(Key.left)), "Left climbs to the tab");
    assert(t.key(KeyEvent(Key.left)), "then closes it");
    assert(!texts(t.build(SurfaceContext.init, 60, hits)).canFind("htop"));
    assert(t.key(KeyEvent(Key.right)));
    assert(texts(t.build(SurfaceContext.init, 60, hits)).canFind("htop"), "Right opens it");
}
