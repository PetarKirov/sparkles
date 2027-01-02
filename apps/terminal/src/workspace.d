/**
The terminal's tabs and splits as a value (`TSS6`, `TSS8`, `TSS14`, `TSS15`):
an ordered list of tabs, each a `DockLayout` of panes, with the focus, the
zoom and what each pane runs. No `TerminalView` lives here — panes are ids,
the instances are the embedder's `TerminalPool` — so every operation is pure,
testable without a pty, and the whole workspace serializes for restore.

Operations refuse rather than overflow: 32 tabs, 16 panes in a tab
($(LREF maxTabs), $(LREF maxPanesPerTab)); a refusal is a value the caller
turns into a toast.
*/
module workspace;

import std.path : dirName;

import sparkles.ui.components.dock : DividerFrame, Axis, DockFrames, dockFrames,
    DockLayout, DockZone, PaneId;
import sparkles.ui.geometry : Rect;
import sparkles.wired.policy : WireOptional, WireSkip;

/// The workspace's limits (`TSS6`).
enum size_t maxTabs = 32;
/// ditto
enum size_t maxPanesPerTab = 16;

/// Why an operation did nothing.
enum Refusal : ubyte
{
    none,         /// it happened
    tooManyTabs,  /// a 33rd tab
    tooManyPanes, /// a 17th pane in a tab
    nothing,      /// nothing to act on (no such pane, a single tab to cycle)
}

/// What a pane runs, and what restore re-creates (`TSS14`).
struct PaneSpec
{
    PaneId id;
    /// A user rename: wins over the program's title (`TPR1`).
    string titlePin;
    /// The working directory, as OSC 7 last reported it (`TPR4`).
    string cwd;
    /// An explicit command (`terminal -- cmd`, a "run command" pane); empty
    /// for the user's shell.
    string command;
    /// A viewer pane's file (`TDV5`): set, the pane shows this document in
    /// the embedded viewer instead of running a program, and restore re-opens
    /// it.
    string document;
    /// Opaque lookup key only. Arguments are kept in a separate private file.
    string resumeKey;

    /// Whether this is a viewer pane.
    bool isDocument() const @safe pure nothrow @nogc => document.length != 0;

    /// `TRX8`: this pane mirrors a Rex block, not a local pty.
    bool remote;
    string rexHostId;
    string rexSessionId;
    string rexWindowId;
    string rexBlockId;
    string rexCreator;
    string rexFlavor;
    string rexOwner;
    string rexLabel; // the server's, which a program's title hides until it changes

    /// Whether this pane mirrors a Rex block.
    bool isRemote() const @safe pure nothrow @nogc => remote;
}

/// Where an opened file goes (`TDV2`), the workspace's half of `open.target`.
enum Placement : ubyte
{
    tab,        /// a new tab after the current one
    splitRight, /// a split to the right of the requesting pane
    splitDown,  /// a split below it
}

/**
Panes that float over a tab's tiled ones (`TRX8`). Only a tab that mirrors a Rex window
has them; the server keeps them from back to front.
*/
struct FloatLayer
{
    string layerId;
    /// Fractions of the tab's area.
    double x = 0, y = 0, width = 1, height = 1;
    /// Its panes run but are not drawn.
    bool minimized;
    DockLayout layout;

    /// The same, deep: see `Tab`.
    this(ref return scope const FloatLayer other) @safe
    {
        layerId = other.layerId;
        x = other.x;
        y = other.y;
        width = other.width;
        height = other.height;
        minimized = other.minimized;
        layout = DockLayout(other.layout);
    }

    /// Where it is in `area`, in cells: inside it, and large enough for its frame.
    Rect within(in Rect area) const @safe pure nothrow @nogc
    {
        import std.algorithm.comparison : clamp, max, min;

        static int cells(double part, int whole) @safe pure nothrow @nogc
            => part > 0 ? cast(int)(clamp(part, 0.0, 1.0) * whole + 0.5) : 0;

        const w = clamp(cells(width, area.width), min(8, area.width), area.width);
        const h = clamp(cells(height, area.height), min(3, area.height), area.height);
        return Rect(area.x + min(cells(x, area.width), area.width - w),
            area.y + min(cells(y, area.height), area.height - h), w, h);
    }
}

/// One floating layer's geometry: its frame's rect and its panes inside the frame.
struct FloatFrame
{
    string layerId;
    Rect rect;
    DockFrames inside;
}

/// One tab: a layout of panes, the focused one and the zoomed one (0: none).
struct Tab
{
    string titlePin;
    DockLayout layout;
    PaneId focused;
    PaneId zoomed;
    /// From back to front; never saved, the server has them.
    @WireOptional(WireSkip.whenEmpty)
    FloatLayer[] floats;

    /// ditto
    this(string titlePin, DockLayout layout, PaneId focused, PaneId zoomed) @safe
    {
        this.titlePin = titlePin;
        this.layout = DockLayout(layout);
        this.focused = focused;
        this.zoomed = zoomed;
    }

    /// A deep copy: the layout's arena is copied with it (`DCK1`).
    this(ref return scope const Tab other) @safe
    {
        titlePin = other.titlePin;
        layout = DockLayout(other.layout);
        focused = other.focused;
        zoomed = other.zoomed;
        foreach (ref f; other.floats)
            floats ~= FloatLayer(f);
    }

    /// Its panes: the tiled ones in layout order, then those that float.
    PaneId[] panes() const @safe
    {
        auto all = layout.panes();
        foreach (ref f; floats)
            all ~= f.layout.panes();
        return all;
    }

    /// The index in `floats` of the layer that holds `id`, or `size_t.max`.
    size_t floatOf(PaneId id) const @safe pure nothrow @nogc
    {
        foreach (i, ref f; floats)
            if (f.layout.nodeOf(id) != uint.max)
                return i;
        return size_t.max;
    }

    /// Whether `id` is one of its panes.
    bool has(PaneId id) const @safe pure nothrow @nogc
        => layout.nodeOf(id) != uint.max || floatOf(id) != size_t.max;
}

/// Directions for focus movement.
enum Direction : ubyte
{
    left,
    right,
    up,
    down,
}

/// Shares the space of two siblings of `layout`: `ratio` for the first.
void applyRatio(ref DockLayout layout, uint beforeNode, uint afterNode, double ratio) @safe pure nothrow @nogc
{
    enum whole = 1_000_000;
    if (beforeNode >= layout.nodes.length || afterNode >= layout.nodes.length)
        return;
    const before = ratio > 0 && ratio < 1 ? cast(int)(ratio * whole + 0.5) : whole / 2;
    with (layout.nodes[beforeNode])
    {
        weight = before < 1 ? 1 : before >= whole ? whole - 1 : before;
        extent = 0;
    }
    with (layout.nodes[afterNode])
    {
        weight = whole - layout.nodes[beforeNode].weight;
        extent = 0;
    }
}

/**
The ratio with which $(LREF applyRatio) puts divider `d` at `pos`, where the two
siblings end at `end`. Sharing rounds down, so it aims at the middle of the cell.
*/
double ratioAt(in DividerFrame d, int pos, int end) @safe pure nothrow @nogc
{
    const whole = end - d.start;
    const ratio = whole > 0 ? (pos - d.start + 0.5) / whole : 0.5;
    return ratio < 0.001 ? 0.001 : ratio > 0.999 ? 0.999 : ratio;
}

/// Where divider `d` sits along its axis, in cells.
int dividerAt(in DividerFrame d) @safe pure nothrow @nogc
    => d.axis == Axis.x ? d.rect.x : d.rect.y;

/**
`pos` clamped to where divider `d` may go: the dock's bounds, narrowed so
neither neighbour gets under four cells where there is room for that.
*/
int dividerClamp(in DividerFrame d, int pos) @safe pure nothrow @nogc
{
    // The dock's bounds already leave each neighbour one cell; three more.
    enum keep = 3;
    const roomy = d.lo + keep <= d.hi - keep;
    const lo = roomy ? d.lo + keep : d.lo, hi = roomy ? d.hi - keep : d.hi;
    return pos < lo ? lo : pos > hi ? hi : pos;
}

/// The tabs and splits.
struct Workspace
{
    Tab[] tabs;
    size_t current;
    PaneSpec[] panes;
    /// The last id minted; ids are never reused within a run.
    PaneId lastId;

    // ── reading ─────────────────────────────────────────────────────────

    /// Whether there is nothing left (the last pane closed: quit, `TSS5`).
    bool empty() const @safe pure nothrow @nogc => tabs.length == 0;

    /// The focused pane of the current tab, 0 when empty.
    PaneId focused() const @safe pure nothrow @nogc
        => tabs.length ? tabs[current].focused : 0;

    /// The spec of `id`, or null.
    inout(PaneSpec)* spec(PaneId id) inout @safe pure nothrow @nogc return
    {
        foreach (ref p; panes)
            if (p.id == id)
                return &p;
        return null;
    }

    /// The tab holding `id`, or `size_t.max`.
    size_t tabOf(PaneId id) const @safe pure nothrow @nogc
    {
        foreach (i, ref t; tabs)
            if (t.has(id))
                return i;
        return size_t.max;
    }

    /// The panes of tab `t`, in layout order.
    PaneId[] panesOf(size_t t) const @safe
        => t < tabs.length ? tabs[t].panes() : null;

    /**
    The current tab's geometry within `area` (cells): every pane's rect and
    the dividers, or — while a pane is zoomed — that pane alone filling the
    area (`TSS8`).
    */
    void frames(in Rect area, ref DockFrames f) const @safe
    {
        if (!tabs.length)
        {
            dockFrames(DockLayout.init, area, f);
            return;
        }
        const t = &tabs[current];
        if (t.zoomed)
        {
            DockLayout solo;
            solo.dividerExtent = 0;
            solo.root = solo.addLeaf(t.zoomed);
            dockFrames(solo, area, f, t.focused);
            return;
        }
        // Panes meet edge to edge: the host draws a thin rule on the boundary
        // and each pane keeps its text off it with padding, so a divider is
        // as thin across as down instead of a whole cell column or row.
        DockLayout l = t.layout;
        l.dividerExtent = 0;
        dockFrames(l, area, f, t.focused);
    }

    /**
    The floating layers of the current tab within `area`, from back to front. They lie
    over a zoomed tiled pane too, and under a zoomed floating one, which fills the area.
    */
    FloatFrame[] floatFrames(in Rect area) const @safe
    {
        if (!tabs.length)
            return null;
        const t = &tabs[current];
        if (t.zoomed && t.layout.nodeOf(t.zoomed) == uint.max)
            return null;
        FloatFrame[] out_;
        foreach (ref f; t.floats)
        {
            if (f.minimized)
                continue;
            out_ ~= FloatFrame(f.layerId, f.within(area));
            DockLayout l = f.layout;
            l.dividerExtent = 0;
            dockFrames(l, out_[$ - 1].rect, out_[$ - 1].inside, t.focused);
        }
        return out_;
    }

    // ── tabs ────────────────────────────────────────────────────────────

    /**
    Opens a tab with one pane running `command` (empty: the shell) in `cwd`,
    after the current tab, and selects it. Returns the new pane, or 0 with
    `why` set.
    */
    PaneId newTab(string cwd, string command, out Refusal why) @safe
    {
        if (tabs.length >= maxTabs)
        {
            why = Refusal.tooManyTabs;
            return 0;
        }
        const id = mint(cwd, command);
        Tab t;
        t.layout.root = t.layout.addLeaf(id);
        t.focused = id;
        const at = tabs.length ? current + 1 : 0;
        tabs = tabs[0 .. at] ~ t ~ tabs[at .. $];
        current = at;
        return id;
    }

    /// Selects tab `i` (0-based); false when there is no such tab.
    bool selectTab(size_t i) @safe pure nothrow @nogc
    {
        if (i >= tabs.length)
            return false;
        current = i;
        return true;
    }

    /// The next or previous tab, wrapping; false with a single tab.
    bool cycleTab(int step) @safe pure nothrow @nogc
    {
        if (tabs.length < 2)
            return false;
        const n = cast(long) tabs.length;
        current = cast(size_t)(((cast(long) current + step) % n + n) % n);
        return true;
    }

    /// Pins (or, empty, clears) the current tab's title.
    void renameTab(string title) @safe pure nothrow @nogc
    {
        if (tabs.length)
            tabs[current].titlePin = title;
    }

    // ── panes ───────────────────────────────────────────────────────────

    /**
    Splits the focused pane: `DockAxis.horizontal` puts the new pane to its
    right, `vertical` below it. The new pane runs the shell in the focused
    pane's directory (`TSS8`) and takes the focus; a zoom ends.
    */
    PaneId split(Axis axis, out Refusal why) @safe
        => splitWith(axis, null, why);

    /**
    Opens `path` in a viewer pane (`TDV2`, `TDV5`): a new tab, or a split
    beside `from` — the pane whose program asked — which is focused first.
    A `from` that is gone opens a tab. The new pane takes the focus; it
    starts in the file's directory, so a split or tab made from it does too.
    */
    PaneId openDocument(string path, Placement where, PaneId from, out Refusal why) @safe
    {
        if (where == Placement.tab || tabOf(from) == size_t.max)
        {
            const id = newTab(path.dirName, null, why);
            if (id)
                spec(id).document = path;
            return id;
        }
        cast(void) focusPane(from);
        return splitWith(where == Placement.splitRight ? Axis.x
            : Axis.y, path, why);
    }

    private PaneId splitWith(Axis axis, string document, out Refusal why) @safe
    {
        if (!tabs.length)
        {
            why = Refusal.nothing;
            return 0;
        }
        auto t = &tabs[current];
        if (t.layout.panes().length >= maxPanesPerTab)
        {
            why = Refusal.tooManyPanes;
            return 0;
        }
        const from = spec(t.focused);
        const id = mint(document.length ? document.dirName
            : from !is null ? from.cwd : null, null);
        spec(id).document = document;

        // A leaf for the new pane beside the root, then moved next to the
        // focused one: `redocked` owns the split's construction rules.
        DockLayout wrapped = DockLayout(t.layout);
        const leaf = wrapped.addLeaf(id);
        wrapped.root = wrapped.addSplit(Axis.x, [wrapped.root, leaf]);
        t.layout = wrapped.redocked(id, t.focused,
            axis == Axis.x ? DockZone.right : DockZone.bottom);
        t.focused = id;
        t.zoomed = 0;
        return id;
    }

    /**
    Closes pane `id` wherever it is. Its tab closes with its last pane; the
    focus moves to what the layout shows in its place. Returns false when
    there was no such pane.
    */
    bool close(PaneId id) @safe
    {
        const ti = tabOf(id);
        if (ti == size_t.max)
            return false;
        foreach (i, ref p; panes)
            if (p.id == id)
            {
                panes = panes[0 .. i] ~ panes[i + 1 .. $];
                break;
            }
        auto t = &tabs[ti];
        PaneId[] keep;
        foreach (p; t.panes())
            if (p != id)
                keep ~= p;
        if (!keep.length)
        {
            tabs = tabs[0 .. ti] ~ tabs[ti + 1 .. $];
            if (current >= tabs.length && current > 0)
                current = tabs.length - 1;
            else if (ti < current)
                current--;
            return true;
        }
        t.layout = t.layout.reconciled(keep);
        FloatLayer[] floats;
        foreach (ref f; t.floats)
        {
            f.layout = f.layout.reconciled(keep);
            if (f.layout.nodes.length)
                floats ~= f;
        }
        t.floats = floats;
        if (t.zoomed == id)
            t.zoomed = 0;
        if (t.focused == id)
            t.focused = t.layout.nodes.length ? t.layout.firstPane(t.layout.root) : keep[0];
        return true;
    }

    /**
    Focuses `id` from outside (`TSS15`, a notification, the log): selects its
    tab, ends a zoom on another pane, focuses it. False for an unknown pane.
    */
    bool focusPane(PaneId id) @safe pure nothrow @nogc
    {
        const ti = tabOf(id);
        if (ti == size_t.max)
            return false;
        current = ti;
        auto t = &tabs[ti];
        if (t.zoomed && t.zoomed != id)
            t.zoomed = 0;
        t.focused = id;
        t.layout.activate(id);
        return true;
    }

    /**
    Moves the focus to the nearest pane in `d` within the current tab laid out
    in `area`: one whose rect lies beyond the focused one's edge and overlaps
    it across, the closest first. False when there is none (or a zoom).
    */
    bool focusToward(Direction d, in Rect area) @safe
    {
        const best = neighbour(d, area);
        if (!best)
            return false;
        tabs[current].focused = best;
        return true;
    }

    /// The pane that `focusToward` finds, or 0.
    PaneId neighbour(Direction d, in Rect area) const @safe
    {
        if (!tabs.length || tabs[current].zoomed)
            return 0;
        DockFrames f;
        frames(area, f);
        const tiled = f.panes.length;
        foreach (ref l; floatFrames(area))
            f.panes ~= l.inside.panes;
        Rect from;
        size_t at = size_t.max;
        foreach (i, ref p; f.panes)
            if (p.pane == focused)
            {
                from = p.rect;
                at = i;
            }
        if (at == size_t.max)
            return 0;

        PaneId best;
        long bestGap = long.max;
        foreach (i, ref p; f.panes)
        {
            if (p.pane == focused)
                continue;
            const r = p.rect;
            long gap;
            bool across;
            // A floating pane overlaps others, so the middles say what is where.
            if (i >= tiled || at >= tiled)
            {
                const dx = (2L * r.x + r.width) - (2L * from.x + from.width);
                const dy = (2L * r.y + r.height) - (2L * from.y + from.height);
                const ahead = d == Direction.left ? -dx : d == Direction.right ? dx
                    : d == Direction.up ? -dy : dy;
                const aside = d == Direction.left || d == Direction.right ? dy : dx;
                // At equal height the nearer one; aside counts as far as ahead.
                gap = ahead + (aside < 0 ? -aside : aside);
                if (ahead > 0 && gap < bestGap)
                {
                    bestGap = gap;
                    best = p.pane;
                }
                continue;
            }
            final switch (d)
            {
                case Direction.left:
                    gap = from.x - (r.x + r.width);
                    across = r.y < from.y + from.height && from.y < r.y + r.height;
                    break;
                case Direction.right:
                    gap = r.x - (from.x + from.width);
                    across = r.y < from.y + from.height && from.y < r.y + r.height;
                    break;
                case Direction.up:
                    gap = from.y - (r.y + r.height);
                    across = r.x < from.x + from.width && from.x < r.x + r.width;
                    break;
                case Direction.down:
                    gap = r.y - (from.y + from.height);
                    across = r.x < from.x + from.width && from.x < r.x + r.width;
                    break;
            }
            if (across && gap >= 0 && gap < bestGap)
            {
                bestGap = gap;
                best = p.pane;
            }
        }
        return best;
    }

    /// Exchanges two tabs; the current one stays current.
    void swapTabs(size_t a, size_t b) @safe
    {
        auto moved = Tab(tabs[a]);
        tabs[a] = Tab(tabs[b]);
        tabs[b] = moved;
        current = current == a ? b : current == b ? a : current;
    }

    /// Toggles the focused pane filling its tab (`TSS8`).
    void toggleZoom() @safe pure nothrow @nogc
    {
        if (!tabs.length)
            return;
        auto t = &tabs[current];
        t.zoomed = t.zoomed ? 0 : t.focused;
    }

    /**
    Resizes a split of the current tab (`TSS10`): the child before the divider
    takes `extent` cells along the split's axis and the one after it flexes.
    */
    void resizeSplit(uint beforeNode, uint afterNode, int extent) @safe pure nothrow @nogc
    {
        if (!tabs.length || extent < 1)
            return;
        auto nodes = tabs[current].layout.nodes;
        if (beforeNode >= nodes.length || afterNode >= nodes.length)
            return;
        nodes[beforeNode].extent = extent;
        nodes[afterNode].extent = 0;
    }

    /**
    Gives the split between `beforeNode` and `afterNode` of the current tab the ratio
    `ratio`, as a Rex view states it (`TRX8`).
    */
    void setRatio(uint beforeNode, uint afterNode, double ratio) @safe pure nothrow @nogc
    {
        if (tabs.length)
            applyRatio(tabs[current].layout, beforeNode, afterNode, ratio);
    }

    /**
    Moves divider `d` (one of `frames`'s) to `pos` along its axis, clamped by
    `dividerClamp`; false when it stays where it is (`TSS10`).
    */
    bool moveDivider(in DividerFrame d, int pos) @safe pure nothrow @nogc
    {
        pos = dividerClamp(d, pos);
        if (pos == dividerAt(d))
            return false;
        resizeSplit(d.beforeNode, d.afterNode, pos - d.start);
        return true;
    }

    /**
    Moves the focused pane's border toward `d` by `step` cells (`TSS8`): the
    divider on that side when there is one, which grows the pane, else the one
    on the opposite side, which shrinks it — as tmux's `resize-pane` does.
    False when no divider borders the pane along that axis, or it is pinned.
    */
    bool resizeToward(Direction d, in Rect area, int step = 2) @safe
    {
        DividerFrame border;
        int pos;
        return borderToward(d, area, step, border, pos) && moveDivider(border, pos);
    }

    /// The divider that `resizeToward` moves, and where to.
    bool borderToward(Direction d, in Rect area, int step, out DividerFrame border, out int pos) const @safe
    {
        if (!tabs.length || tabs[current].zoomed)
            return false;
        DockFrames f;
        frames(area, f);
        Rect p;
        bool have;
        foreach (ref pf; f.panes)
            if (pf.pane == focused)
            {
                p = pf.rect;
                have = true;
            }
        if (!have)
            return false;

        const across = d == Direction.left || d == Direction.right;
        const axis = across ? Axis.x : Axis.y;
        const forward = d == Direction.right || d == Direction.down;
        // Whether `v` borders the pane on its far (`after`) or near side.
        bool borders(in DividerFrame v, bool after)
        {
            const r = v.rect;
            if (across)
                return (after ? r.x == p.x + p.width : r.x + r.width == p.x)
                    && r.y <= p.y && p.y + p.height <= r.y + r.height;
            return (after ? r.y == p.y + p.height : r.y + r.height == p.y)
                && r.x <= p.x && p.x + p.width <= r.x + r.width;
        }
        foreach (side; [forward, !forward])
            foreach (ref v; f.dividers)
                if (v.axis == axis && borders(v, side))
                {
                    border = v;
                    pos = dividerAt(v) + (forward ? step : -step);
                    return true;
                }
        return false;
    }

    /// Records a pane's working directory (OSC 7, `TPR4`).
    void setCwd(PaneId id, string cwd) @safe pure nothrow @nogc
    {
        if (auto p = spec(id))
            p.cwd = cwd;
    }

    /// Mints a pane mirrored from a Rex block (`TRX8`).
    PaneId mintRemote(string label, string hostId, string sessionId, string windowId,
        string blockId, string creator, string flavor, string owner) @safe pure nothrow
    {
        const id = ++lastId;
        panes ~= PaneSpec(id: id, titlePin: label, remote: true,
            rexHostId: hostId, rexSessionId: sessionId, rexWindowId: windowId,
            rexBlockId: blockId, rexCreator: creator, rexFlavor: flavor, rexOwner: owner,
            rexLabel: label);
        return id;
    }
    private PaneId mint(string cwd, string command) @safe pure nothrow
    {
        const id = ++lastId;
        panes ~= PaneSpec(id: id, cwd: cwd, command: command);
        return id;
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Restore (`TSS14`).
// ─────────────────────────────────────────────────────────────────────────────

/// The workspace as saved: what restore needs and nothing else.
struct SavedWorkspace
{
    /// Bumped when the shape changes incompatibly; an unknown one is discarded.
    int format = 1;
    Tab[] tabs;
    size_t current;
    PaneSpec[] panes;
    /// `TRX8`: last selected Rex host, session, window and focused block.
    @WireOptional()
    string rexHostId;
    @WireOptional()
    string rexSessionId;
    @WireOptional()
    string rexWindowId;
    @WireOptional()
    string rexFocusedBlockId;
}

/// The saved form of `w`.
SavedWorkspace saved(in Workspace w) @safe
{
    SavedWorkspace s;
    foreach (ref t; w.tabs)
        s.tabs ~= Tab(t.titlePin, DockLayout(t.layout), t.focused, t.zoomed);
    s.current = w.current;
    s.panes = w.panes.dup;
    return s;
}

/**
The workspace a saved one describes, made consistent: a tab whose layout
names a pane with no spec loses it (and is dropped when that leaves it
empty), the focus and zoom are re-pointed when they name a lost pane, the
current tab is clamped, and new ids continue after the largest kept one.
Empty when nothing usable survived — the caller starts fresh.
*/
Workspace restored(SavedWorkspace s) @safe
{
    Workspace w;
    if (s.format != SavedWorkspace.init.format)
        return w;
    PaneId[] known;
    foreach (ref p; s.panes)
        known ~= p.id;
    foreach (ref t; s.tabs)
    {
        auto layout = t.layout.reconciled(known);
        if (!layout.nodes.length)
            continue;
        const ids = layout.panes();
        bool has(PaneId id)
        {
            foreach (x; ids)
                if (x == id)
                    return true;
            return false;
        }

        Tab k = Tab(t.titlePin, layout, t.focused, t.zoomed);
        if (!has(k.focused))
            k.focused = layout.firstPane(layout.root);
        if (k.zoomed && !has(k.zoomed))
            k.zoomed = 0;
        w.tabs ~= k;
        foreach (id; ids)
            foreach (ref p; s.panes)
                if (p.id == id)
                {
                    w.panes ~= p;
                    if (id > w.lastId)
                        w.lastId = id;
                }
    }
    w.current = s.current < w.tabs.length ? s.current : (w.tabs.length ? w.tabs.length - 1 : 0);
    return w;
}

// ─────────────────────────────────────────────────────────────────────────────
// Tests.
// ─────────────────────────────────────────────────────────────────────────────

version (unittest)
{
    private Workspace oneTab(out PaneId first) @safe
    {
        Workspace w;
        Refusal why;
        first = w.newTab("/home", null, why);
        assert(first && why == Refusal.none);
        return w;
    }

    private enum Rect screen = Rect(0, 0, 80, 24);
}

@("workspace.splitFocusAndClose")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    const b = w.split(Axis.x, why);
    assert(b && w.focused == b, "a split takes the focus");
    assert(w.spec(b).cwd == "/home", "in the focused pane's directory (TSS8)");
    const c = w.split(Axis.y, why);
    assert(w.panesOf(0).length == 3);

    // a | b over c: the geometry says b is right of a, c below b.
    DockFrames f;
    w.frames(screen, f);
    Rect ra, rb, rc;
    foreach (ref p; f.panes)
        (p.pane == a ? ra : p.pane == b ? rb : rc) = p.rect;
    assert(rb.x > ra.x && rc.y > rb.y && rc.x == rb.x);

    assert(w.focusToward(Direction.up, screen) && w.focused == b);
    assert(w.focusToward(Direction.left, screen) && w.focused == a);
    assert(!w.focusToward(Direction.left, screen), "nothing further left");
    assert(w.focusToward(Direction.right, screen));

    // Closing the focused pane hands the focus on; the last pane takes the
    // tab and then the workspace with it.
    assert(w.close(w.focused));
    assert(w.panesOf(0).length == 2 && w.focused != 0);
    assert(w.close(b) || w.close(c));
    foreach (id; w.panesOf(0).dup)
        assert(w.close(id));
    assert(w.empty, "the last pane quits (TSS5)");
}

@("workspace.tabsCycleAndLimits")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    assert(!w.cycleTab(1), "one tab does not cycle");
    const b = w.newTab("/tmp", "htop", why);
    assert(w.current == 1 && w.spec(b).command == "htop");
    assert(w.cycleTab(1) && w.current == 0);
    assert(w.cycleTab(-1) && w.current == 1);

    while (w.tabs.length < maxTabs)
        cast(void) w.newTab(null, null, why);
    assert(w.newTab(null, null, why) == 0 && why == Refusal.tooManyTabs);

    PaneId first;
    auto x = oneTab(first);
    while (x.panesOf(0).length < maxPanesPerTab)
        cast(void) x.split(Axis.x, why);
    assert(x.split(Axis.y, why) == 0 && why == Refusal.tooManyPanes);
}

@("workspace.zoomAndFocusFromOutside")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    const b = w.split(Axis.x, why);
    w.toggleZoom();
    DockFrames f;
    w.frames(screen, f);
    assert(f.panes.length == 1 && f.panes[0].pane == b && f.panes[0].rect == screen);

    const c = w.newTab(null, null, why);
    assert(w.current == 1 && w.focused == c);

    // A notification names `a`: its tab is selected, b's zoom ends (TSS15).
    assert(w.focusPane(a));
    assert(w.current == 0 && w.focused == a && w.tabs[0].zoomed == 0);
    assert(!w.focusPane(999));
}

@("workspace.savedRoundTripsAndDegrades")
@system unittest
{
    import sparkles.wired.json : fromJSON, toJSON;

    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    const b = w.split(Axis.y, why);
    w.setCwd(b, "/srv");
    w.renameTab("work");
    cast(void) w.newTab("/tmp", "make test", why);

    auto text = toJSON(saved(w));
    assert(!text.hasError, text.error.toString);
    auto back = fromJSON!SavedWorkspace(text.value[]);
    assert(!back.hasError, back.error.toString);
    auto r = restored(back.value);
    assert(r.tabs.length == 2 && r.current == 1);
    assert(r.tabs[0].titlePin == "work" && r.panesOf(0).length == 2);
    assert(r.spec(b).cwd == "/srv");
    assert(r.lastId == w.lastId, "new ids continue after the kept ones");

    // A pane whose spec is gone drops out; an unknown format is discarded.
    auto s = saved(w);
    s.panes = s.panes[1 .. $];
    auto partial = restored(s);
    assert(partial.panesOf(0).length == 1 && partial.focused != 0);
    s.format = 99;
    assert(restored(s).empty);

    auto legacy = fromJSON!SavedWorkspace(
        `{"format":1,"tabs":[],"current":0,"panes":[]}`);
    assert(!legacy.hasError, legacy.error.toString);
    assert(legacy.value.rexHostId.length == 0 && legacy.value.rexSessionId.length == 0);
}

@("workspace.resizeSplit.movesTheDivider")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    cast(void) w.split(Axis.x, why);
    DockFrames f;
    w.frames(screen, f);
    assert(f.dividers.length == 1);
    const d = f.dividers[0];
    w.resizeSplit(d.beforeNode, d.afterNode, 20);
    w.frames(screen, f);
    assert(f.panes[0].rect.width == 20 || f.panes[1].rect.width == 20, "the left pane is 20 wide");
}

@("workspace.applyRatio.aDividerLandsWhereItIsPut")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    cast(void) w.split(Axis.x, why);
    DockFrames f;
    foreach (pos; 1 .. 78)
    {
        w.frames(screen, f);
        const d = f.dividers[0];
        const put = dividerClamp(d, pos);
        w.setRatio(d.beforeNode, d.afterNode, ratioAt(d, put, d.hi + 1));
        w.frames(screen, f);
        assert(dividerAt(f.dividers[0]) == put);
    }
    // What no view should say is an even split.
    foreach (wrong; [0.0, 1.0, -3.0, double.nan, double.infinity])
    {
        w.setRatio(f.dividers[0].beforeNode, f.dividers[0].afterNode, wrong);
        w.frames(screen, f);
        const gap = f.panes[0].rect.width - f.panes[1].rect.width;
        assert(gap >= -1 && gap <= 1);
    }
}

version (unittest) private FloatLayer floating(string layerId, PaneId id, double x, double y, double w, double h) @safe
{
    FloatLayer l = {layerId: layerId, x: x, y: y, width: w, height: h};
    l.layout.root = l.layout.addLeaf(id);
    return l;
}

@("workspace.floats.framesFocusZoomAndClose")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    PaneId mint(string block) => w.mintRemote(block, null, null, null, block, null, null, null);
    const back = mint("block:back"), front = mint("block:front");
    w.tabs[0].floats = [floating("layer:1", back, 0.5, 0.0, 0.5, 0.5), floating("layer:2", front, 0.9, 0.9, 0.5, 0.5)];

    auto l = w.floatFrames(screen);
    assert(l.length == 2 && l[0].layerId == "layer:1" && l[1].layerId == "layer:2", "back to front");
    assert(l[0].rect == Rect(40, 0, 40, 12) && l[0].inside.panes[0].rect == l[0].rect);
    assert(l[1].rect == Rect(40, 12, 40, 12), "one that leaves the tab is brought back in");
    assert(w.panesOf(0) == [a, back, front] && w.tabOf(front) == 0);

    assert(w.focusToward(Direction.right, screen) && w.focused == back);
    assert(w.focusToward(Direction.down, screen) && w.focused == front);

    // A minimized layer is not drawn, and a zoomed floating pane is alone.
    w.tabs[0].floats[0].minimized = true;
    assert(w.floatFrames(screen).length == 1);
    w.tabs[0].zoomed = front;
    assert(w.floatFrames(screen).length == 0);
    DockFrames f;
    w.frames(screen, f);
    assert(f.panes.length == 1 && f.panes[0].pane == front && f.panes[0].rect == screen);
    // A zoomed tiled one is under those that float.
    w.tabs[0].zoomed = a;
    assert(w.floatFrames(screen).length == 1);

    // The copy of a tab owns its layers.
    auto copy = Tab(w.tabs[0]);
    copy.floats[0].layout.nodes[0].weight = 77;
    assert(w.tabs[0].floats[0].layout.nodes[0].weight != 77);

    // Closing the last pane of a layer closes the layer, and of the tiled ones, not the tab.
    assert(w.close(back) && w.tabs[0].floats.length == 1);
    w.tabs[0].zoomed = 0;
    assert(w.focusPane(a) && w.close(a) && w.tabs.length == 1 && w.focused == front);
}

@("workspace.swapTabs.theCurrentOneStaysCurrent")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    const b = w.openDocument("/tmp/b", Placement.tab, a, why);
    assert(w.current == 1);
    w.swapTabs(1, 0);
    assert(w.current == 0 && w.focused == b && w.panesOf(1) == [a]);
    w.swapTabs(1, 0);
    assert(w.current == 1 && w.focused == b);
}

@("workspace.openDocument.tabOrSplitBesideTheRequester")
@system unittest
{
    import sparkles.wired.json : fromJSON, toJSON;

    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    const b = w.split(Axis.x, why);

    // A split opens beside the pane that asked, not the focused one, and
    // takes the focus (`TDV2`).
    const v = w.openDocument("/srv/notes/README.md", Placement.splitDown, a, why);
    assert(v && w.focused == v && w.spec(v).isDocument);
    assert(w.spec(v).cwd == "/srv/notes", "a viewer starts in its file's directory");
    DockFrames f;
    w.frames(screen, f);
    Rect ra, rv;
    foreach (ref p; f.panes)
        if (p.pane == a)
            ra = p.rect;
        else if (p.pane == v)
            rv = p.rect;
    assert(rv.y > ra.y && rv.x == ra.x, "below the requester");
    assert(!w.spec(b).isDocument);

    // A tab; and a requester that is gone opens a tab too.
    const t = w.openDocument("/tmp/x.csv", Placement.tab, a, why);
    assert(w.current == 1 && w.focused == t && w.panesOf(1).length == 1);
    const g = w.openDocument("/tmp/y.png", Placement.splitRight, 999, why);
    assert(w.tabs.length == 3 && w.focused == g);

    // Restore re-opens the path (`TDV5`).
    auto text = toJSON(saved(w));
    assert(!text.hasError);
    auto back = fromJSON!SavedWorkspace(text.value[]);
    assert(!back.hasError, back.error.toString);
    assert(restored(back.value).spec(v).document == "/srv/notes/README.md");
}

@("workspace.resizeToward.growsTowardElseShrinks")
@safe unittest
{
    PaneId a;
    auto w = oneTab(a);
    Refusal why;
    const b = w.split(Axis.x, why);
    assert(w.focused == b);

    int widthOf(PaneId id)
    {
        DockFrames f;
        w.frames(screen, f);
        foreach (ref p; f.panes)
            if (p.pane == id)
                return p.rect.width;
        return 0;
    }

    // The right pane has a divider on its left only: Left grows it, Right
    // moves that same divider back — the pane shrinks.
    const before = widthOf(b);
    assert(w.resizeToward(Direction.left, screen));
    assert(widthOf(b) == before + 2);
    assert(w.resizeToward(Direction.right, screen));
    assert(widthOf(b) == before);
    assert(!w.resizeToward(Direction.up, screen), "no divider along that axis");

    // Never past four cells of the other pane.
    foreach (_; 0 .. 100)
        cast(void) w.resizeToward(Direction.left, screen);
    assert(widthOf(a) == 4);
}

@("workspace.mintRemote.carriesBlockIdentity")
@safe pure nothrow unittest
{
    Workspace w;
    const id = w.mintRemote("shell", "host-1", "session-1", "window-1", "block-1",
        "com.superlogical.terminal", "com.superlogical.terminal.shell", "client:1");
    assert(id != 0);
    auto p = w.spec(id);
    assert(p !is null && p.isRemote && !p.isDocument);
    assert(p.titlePin == "shell" && p.rexHostId == "host-1"
        && p.rexSessionId == "session-1" && p.rexWindowId == "window-1"
        && p.rexBlockId == "block-1"
        && p.rexCreator == "com.superlogical.terminal"
        && p.rexFlavor == "com.superlogical.terminal.shell"
        && p.rexOwner == "client:1");
    const other = w.mintRemote("logs", "host-1", "session-1", "window-1", "block-2",
        "plugin", "viewer", null);
    assert(other > id && w.panes.length == 2);
}
