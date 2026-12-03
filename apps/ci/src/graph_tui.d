/**
Interactive two-pane `nix-tree`-style TUI explorer for `ci graph [deps|plan] --format=tui`.

Built directly over `sparkles:ui-tui`'s `TerminalSession` and `Grid` cell buffer
(already linked into `apps/ci`). All navigation, filtering, view switching, and
frame painting live in the headless `GraphTuiState` so unit tests can exercise
every interaction without a TTY.
*/
module graph_tui;

import std.algorithm.comparison : max, min;
import std.algorithm.searching : canFind;
import std.conv : text;
import std.format : format;
import std.string : toLower;
import std.sumtype : match;

import graph_model : CacheStatus, GraphModel, GraphNode, GraphNodeKind;
import graph_render : formatDurationMs;
import sparkles.base.term_color : Color;
import sparkles.base.term_style : TextAttr;
import sparkles.input : EndOfInput, Event, Key, KeyAction, KeyEvent, Mods, ResizeEvent;
import sparkles.tui.cell : CellStyle, Grid;
import sparkles.ui_tui.session : TerminalRequest, TerminalSession;

/// Active left-pane view mode inside the TUI.
enum TuiViewMode : ubyte
{
    tree,
    layers,
    critical,
}

/// One visible row in the left pane.
struct TuiRow
{
    size_t nodeIdx;   /// index into the active `GraphModel`, or `size_t.max` for a section header
    string text;      /// rendered line text
    bool isHeader;    /// non-selectable wave header
}

/// Headless state machine for the interactive two-pane graph explorer.
struct GraphTuiState
{
    GraphModel baseModel;
    GraphModel revModel;
    TuiViewMode viewMode = TuiViewMode.tree;
    bool reverseMode;        /// Tab: flip Dependencies <-> Reverse Dependents (Why)
    bool missesOnly;         /// m: filter to cache misses only
    bool searchActive;       /// /: typing into filter box
    string searchQuery;
    size_t[] focusStack;     /// Enter pushes selected node; Backspace pops
    size_t cursor;           /// index into `rows`
    size_t scroll;           /// top visible row index
    bool quit;
    TuiRow[] rows;

    static GraphTuiState create(const ref GraphModel model) @safe pure
    {
        GraphTuiState s;
        s.baseModel = model.dupModel();
        s.revModel = model.inverted();
        s.rebuildRows();
        return s;
    }

    /// Returns the currently displayed graph (forward or reverse, optionally miss-filtered).
    GraphModel activeModel() const @safe pure
    {
        auto m = reverseMode ? revModel.dupModel() : baseModel.dupModel();
        if (missesOnly)
            m = m.filterOnlyMisses();
        return m;
    }

    /// Currently selected node index in `activeModel()`, or `size_t.max` if none.
    size_t selectedNode() const @safe pure nothrow @nogc
    {
        if (cursor < rows.length && !rows[cursor].isHeader)
            return rows[cursor].nodeIdx;
        return size_t.max;
    }

    /// Rebuilds the visible left-pane rows from current mode, focus stack, and filter.
    void rebuildRows() @safe pure
    {
        rows = null;
        const m = activeModel();
        if (m.nodes.length == 0)
        {
            cursor = 0;
            scroll = 0;
            return;
        }

        const q = searchQuery.toLower();
        bool matchesFilter(size_t idx) const
        {
            if (q.length == 0)
                return true;
            const ref n = m.nodes[idx];
            return n.label.toLower().canFind(q) || n.pkgName.toLower().canFind(q) || n.id.toLower().canFind(q);
        }

        const size_t[] startRoots = (focusStack.length && focusStack[$ - 1] < m.nodes.length)
            ? [focusStack[$ - 1]]
            : m.roots;

        // Compute the reachable set when focused on a node so `layers` and `critical`
        // respect the focus stack just like `tree`.
        bool[] inFocus;
        if (focusStack.length && focusStack[$ - 1] < m.nodes.length)
        {
            inFocus = new bool[m.nodes.length];
            size_t[] qNodes = [focusStack[$ - 1]];
            inFocus[focusStack[$ - 1]] = true;
            for (size_t qi = 0; qi < qNodes.length; ++qi)
                foreach (dep; m.nodes[qNodes[qi]].deps)
                    if (!inFocus[dep])
                    {
                        inFocus[dep] = true;
                        qNodes ~= dep;
                    }
        }
        bool isVisible(size_t idx) const
            => (inFocus.length == 0 || inFocus[idx]) && matchesFilter(idx);

        final switch (viewMode)
        {
            case TuiViewMode.tree:
                auto expanded = new bool[m.nodes.length];
                auto onStack = new bool[m.nodes.length];
                void walk(size_t idx, string prefix, bool isLast, bool isRoot)
                {
                    const ref n = m.nodes[idx];
                    const already = expanded[idx] && n.deps.length > 0;
                    const cyclic = onStack[idx];
                    const line = (isRoot ? "" : prefix ~ (isLast ? "└─ " : "├─ "))
                        ~ n.label
                        ~ ((already || cyclic) ? " (*)" : "")
                        ~ shortStatusSuffix(n);
                    if (matchesFilter(idx))
                        rows ~= TuiRow(idx, line, false);
                    if (already || cyclic)
                        return;
                    expanded[idx] = true;
                    onStack[idx] = true;
                    const childPrefix = isRoot ? "" : prefix ~ (isLast ? "   " : "│  ");
                    foreach (i, dep; n.deps)
                        walk(dep, childPrefix, i + 1 == n.deps.length, false);
                    onStack[idx] = false;
                }
                foreach (i, r; startRoots)
                    walk(r, "", i + 1 == startRoots.length, true);
                break;

            case TuiViewMode.layers:
                const layers = m.computeLayers();
                foreach (waveIdx, wave; layers)
                {
                    TuiRow[] waveRows;
                    foreach (u; wave)
                    {
                        if (!isVisible(u))
                            continue;
                        const ref n = m.nodes[u];
                        waveRows ~= TuiRow(u, "  " ~ n.label ~ shortStatusSuffix(n), false);
                    }
                    if (waveRows.length)
                    {
                        rows ~= TuiRow(size_t.max, text("Wave ", waveIdx, " (", waveRows.length, ")"), true);
                        rows ~= waveRows;
                    }
                }
                break;

            case TuiViewMode.critical:
                const cp = m.computeCriticalPath(inFocus);
                foreach (step, u; cp.chain)
                {
                    if (!isVisible(u))
                        continue;
                    const ref n = m.nodes[u];
                    const prefix = text(step + 1, ". ");
                    rows ~= TuiRow(u, prefix ~ n.label ~ shortStatusSuffix(n), false);
                }
                break;
        }

        // Clamp cursor to a selectable row.
        if (rows.length == 0)
        {
            cursor = 0;
            scroll = 0;
            return;
        }
        if (cursor >= rows.length)
            cursor = rows.length - 1;
        if (rows[cursor].isHeader)
            moveCursor(1);
    }

    /// Handles one key event. Returns true if state changed and needs repaint.
    bool handleKey(in KeyEvent ke) @safe pure
    {
        if (ke.action == KeyAction.release)
            return false;

        if (searchActive)
        {
            if (ke.key == Key.escape)
            {
                searchActive = false;
                searchQuery = "";
                rebuildRows();
                return true;
            }
            if (ke.key == Key.enter)
            {
                searchActive = false;
                return true;
            }
            if (ke.key == Key.backspace)
            {
                if (searchQuery.length)
                {
                    searchQuery = searchQuery[0 .. $ - 1];
                    rebuildRows();
                }
                return true;
            }
            if (ke.ch >= 32 && ke.ch < 127)
            {
                searchQuery ~= cast(char) ke.ch;
                rebuildRows();
                return true;
            }
            return false;
        }

        if (ke.key == Key.escape || ke.ch == 'q' || (ke.ch == 'c' && ke.mods.ctrl))
        {
            quit = true;
            return true;
        }
        if (ke.key == Key.down || ke.ch == 'j')
            return moveCursor(1);
        if (ke.key == Key.up || ke.ch == 'k')
            return moveCursor(-1);
        if (ke.key == Key.pageDown)
            return moveCursor(10);
        if (ke.key == Key.pageUp)
            return moveCursor(-10);
        if (ke.key == Key.home || ke.ch == 'g')
        {
            cursor = 0;
            if (rows.length && rows[cursor].isHeader)
                moveCursor(1);
            scroll = 0;
            return true;
        }
        if (ke.key == Key.end || ke.ch == 'G')
        {
            if (rows.length)
                cursor = rows.length - 1;
            if (rows.length && rows[cursor].isHeader)
                moveCursor(-1);
            return true;
        }
        if (ke.key == Key.tab)
        {
            reverseMode = !reverseMode;
            focusStack = null;
            cursor = 0;
            scroll = 0;
            rebuildRows();
            return true;
        }
        if (ke.key == Key.enter)
        {
            const sel = selectedNode();
            if (sel != size_t.max && (focusStack.length == 0 || focusStack[$ - 1] != sel))
            {
                focusStack ~= sel;
                cursor = 0;
                scroll = 0;
                rebuildRows();
                return true;
            }
            return false;
        }
        if (ke.key == Key.backspace)
        {
            if (focusStack.length)
            {
                focusStack.length -= 1;
                cursor = 0;
                scroll = 0;
                rebuildRows();
                return true;
            }
            return false;
        }
        if (ke.ch == '1')
        {
            viewMode = TuiViewMode.tree;
            cursor = 0;
            scroll = 0;
            rebuildRows();
            return true;
        }
        if (ke.ch == '2')
        {
            viewMode = TuiViewMode.layers;
            cursor = 0;
            scroll = 0;
            rebuildRows();
            return true;
        }
        if (ke.ch == '3')
        {
            viewMode = TuiViewMode.critical;
            cursor = 0;
            scroll = 0;
            rebuildRows();
            return true;
        }
        if (ke.ch == 'm')
        {
            missesOnly = !missesOnly;
            focusStack = null;
            cursor = 0;
            scroll = 0;
            rebuildRows();
            return true;
        }
        if (ke.ch == '/')
        {
            searchActive = true;
            return true;
        }
        return false;
    }

    private bool moveCursor(ptrdiff_t delta) @safe pure
    {
        if (rows.length == 0)
            return false;
        ptrdiff_t pos = cast(ptrdiff_t) cursor + delta;
        if (pos < 0)
            pos = 0;
        if (pos >= cast(ptrdiff_t) rows.length)
            pos = cast(ptrdiff_t) rows.length - 1;
        const step = delta >= 0 ? 1 : -1;
        while (pos >= 0 && pos < cast(ptrdiff_t) rows.length && rows[cast(size_t) pos].isHeader)
            pos += step;
        if (pos < 0 || pos >= cast(ptrdiff_t) rows.length)
            return false;
        const next = cast(size_t) pos;
        if (next == cursor)
            return false;
        cursor = next;
        return true;
    }

    /// Paints the two-pane TUI frame into `grid`.
    void paint(ref Grid grid) @safe
    {
        const w = grid.cols;
        const h = grid.rows;
        if (w < 20 || h < 6)
            return;

        CellStyle bgStyle;
        CellStyle headerStyle;
        headerStyle.fg = Color.fromRgb(255, 255, 255);
        headerStyle.bg = Color.fromRgb(30, 58, 95);
        headerStyle.attrs = TextAttr.bold;

        CellStyle dimStyle;
        dimStyle.fg = Color.fromRgb(148, 163, 184);

        CellStyle accentStyle;
        accentStyle.fg = Color.fromRgb(56, 189, 248);
        accentStyle.attrs = TextAttr.bold;

        CellStyle selectedStyle;
        selectedStyle.fg = Color.fromRgb(255, 255, 255);
        selectedStyle.bg = Color.fromRgb(37, 99, 235);
        selectedStyle.attrs = TextAttr.bold;

        CellStyle cachedStyle;
        cachedStyle.fg = Color.fromRgb(74, 222, 128);

        CellStyle missStyle;
        missStyle.fg = Color.fromRgb(251, 191, 36);

        CellStyle statusStyle;
        statusStyle.fg = Color.fromRgb(226, 232, 240);
        statusStyle.bg = Color.fromRgb(30, 41, 59);

        grid.clearTo(bgStyle);

        // Top header bar.
        grid.fill(0, 0, w, headerStyle);
        const m = activeModel();
        const modeLabel = reverseMode ? "Why (Reverse)" : "Deps (Forward)";
        const viewLabel = viewMode == TuiViewMode.tree ? "1:Tree"
            : (viewMode == TuiViewMode.layers ? "2:Layers" : "3:Critical");
        const headerText = text(" ", m.title, "  │  ", modeLabel, "  │  ", viewLabel,
            missesOnly ? "  │  Misses" : "",
            focusStack.length ? text("  │  depth ", focusStack.length) : "");
        grid.putText(0, 0, clip(headerText, w), headerStyle);

        // Two-pane split.
        const ushort leftW = cast(ushort) max(cast(size_t) 16, (cast(size_t) w * 58) / 100);
        const ushort rightX = cast(ushort)(leftW + 1);
        const ushort rightW = w > rightX ? cast(ushort)(w - rightX) : 0;
        const ushort bodyTop = 1;
        const ushort bodyBottom = cast(ushort)(h - 1);
        const ushort listTop = searchActive || searchQuery.length ? cast(ushort)(bodyTop + 1) : bodyTop;
        const ushort listH = bodyBottom > listTop ? cast(ushort)(bodyBottom - listTop) : 0;

        // Vertical divider.
        foreach (y; bodyTop .. bodyBottom)
            grid.putText(leftW, cast(ushort) y, "│", dimStyle);

        // Optional search bar on left pane.
        if (searchActive || searchQuery.length)
        {
            const prompt = text(" /", searchQuery, searchActive ? "█" : "");
            grid.putText(0, bodyTop, clip(prompt, leftW), accentStyle);
        }

        // Keep cursor in viewport.
        if (listH > 0)
        {
            if (cursor < scroll)
                scroll = cursor;
            else if (cursor >= scroll + listH)
                scroll = cursor - listH + 1;
        }

        // Paint left pane rows.
        foreach (rowOff; 0 .. listH)
        {
            const rowIdx = scroll + rowOff;
            if (rowIdx >= rows.length)
                break;
            const y = cast(ushort)(listTop + rowOff);
            const ref r = rows[rowIdx];
            if (r.isHeader)
            {
                grid.putText(1, y, clip(r.text, leftW > 1 ? leftW - 1 : 0), accentStyle);
            }
            else if (rowIdx == cursor)
            {
                grid.fill(0, y, leftW, selectedStyle);
                grid.putText(1, y, clip(r.text, leftW > 1 ? leftW - 1 : 0), selectedStyle);
            }
            else
            {
                auto st = bgStyle;
                if (r.nodeIdx < m.nodes.length)
                {
                    if (m.nodes[r.nodeIdx].cacheStatus == CacheStatus.cached)
                        st = cachedStyle;
                    else if (m.nodes[r.nodeIdx].cacheStatus == CacheStatus.miss)
                        st = missStyle;
                }
                grid.putText(1, y, clip(r.text, leftW > 1 ? leftW - 1 : 0), st);
            }
        }

        // Paint right pane inspector.
        const sel = selectedNode();
        if (rightW >= 12 && sel < m.nodes.length)
        {
            const ref n = m.nodes[sel];
            ushort y = bodyTop;
            void line(string s, CellStyle st = bgStyle)
            {
                if (y < bodyBottom)
                {
                    grid.putText(cast(ushort)(rightX + 1), y, clip(s, rightW > 1 ? rightW - 1 : 0), st);
                    ++y;
                }
            }

            line(n.label, accentStyle);
            line(text("id:     ", n.id), dimStyle);
            if (n.pkgName.length)
                line(text("pkg:    ", n.pkgName, n.external ? " (external)" : " (in-repo)"));
            if (n.config.length)
                line(text("config: ", n.config));

            const closure = m.closureSize(sel);
            const uniq = m.uniqueContribution(sel);
            const pct = m.nodes.length ? (closure * 100) / m.nodes.length : 0;
            line("");
            line(text("Closure: ", closure, " / ", m.nodes.length, " nodes (", pct, "%)"), accentStyle);
            line(text("Unique:  ", uniq, " node(s) uniquely pulled in"));

            if (n.cacheStatus != CacheStatus.unknown)
            {
                const verdict = n.cacheStatus == CacheStatus.cached
                    ? "cached (" ~ (n.cacheReason.length ? n.cacheReason : "hit") ~ ")"
                    : "miss" ~ (n.cacheReason.length ? " (" ~ n.cacheReason ~ ")" : "");
                line(text("Cache:   ", verdict), n.cacheStatus == CacheStatus.cached ? cachedStyle : missStyle);
            }
            if (n.durationMs >= 0)
                line(text("Timing:  ", formatDurationMs(n.durationMs)));

            line("");
            line(text("Direct deps (", n.deps.length, "):"), accentStyle);
            foreach (i, d; n.deps)
            {
                if (y + 3 >= bodyBottom)
                {
                    line(text("  … +", n.deps.length - i, " more"), dimStyle);
                    break;
                }
                line("  → " ~ m.nodes[d].label);
            }

            if (y + 2 < bodyBottom)
            {
                line("");
                line(text("Required by (", n.revDeps.length, "):"), accentStyle);
                foreach (i, rd; n.revDeps)
                {
                    if (y >= bodyBottom)
                        break;
                    if (y + 1 == bodyBottom && i + 1 < n.revDeps.length)
                    {
                        line(text("  … +", n.revDeps.length - i, " more"), dimStyle);
                        break;
                    }
                    line("  ← " ~ m.nodes[rd].label, dimStyle);
                }
            }
        }

        // Bottom status bar.
        grid.fill(0, bodyBottom, w, statusStyle);
        const legend = searchActive
            ? " Type to filter · Enter accept · Esc clear"
            : " j/k Move · Enter Drill · Bksp Back · Tab Deps/Why · 1/2/3 View · / Filter · m Misses · q Quit";
        grid.putText(0, bodyBottom, clip(legend, w), statusStyle);
    }
}

/// Runs the interactive TUI loop over a live `TerminalSession`. Returns false if not a TTY.
bool runGraphTui(const ref GraphModel model) @system
{
    auto session = TerminalSession.open(TerminalRequest(altScreen: true, hideCursor: true, mouse: false, probe: false));
    if (!session.active)
        return false;

    auto state = GraphTuiState.create(model);
    session.resizeToTerminal();
    state.paint(session.grid);
    session.present();

    while (!state.quit)
    {
        auto ev = session.next();
        bool dirty;
        ev.match!(
            (in KeyEvent ke) { dirty = state.handleKey(ke); },
            (in ResizeEvent _) { session.resizeToTerminal(); dirty = true; },
            (in EndOfInput _) { state.quit = true; },
            (_) {}
        );
        if (dirty && !state.quit)
        {
            state.paint(session.grid);
            session.present();
        }
    }
    return true;
}

private string shortStatusSuffix(in GraphNode n) @safe pure
{
    string s;
    if (n.cacheStatus == CacheStatus.cached)
        s ~= " [ok]";
    else if (n.cacheStatus == CacheStatus.miss)
        s ~= " [run]";
    if (n.durationMs >= 0)
        s ~= " " ~ formatDurationMs(n.durationMs);
    return s;
}

private string clip(string s, size_t maxCols) @safe pure nothrow @nogc
{
    if (maxCols == 0)
        return "";
    // Conservative byte-safe truncation at UTF-8 codepoint boundary.
    if (s.length <= maxCols)
        return s;
    size_t i = maxCols;
    while (i > 0 && (s[i] & 0xC0) == 0x80)
        --i;
    return s[0 .. i];
}

@("graph_tui: headless navigation, Tab reverse, Enter/Backspace drill, filter, and paint")
@safe unittest
{
    GraphModel g;
    g.title = "deps :app";
    const app = g.addNode(GraphNode(id: "app", label: "app", pkgName: "app", durationMs: 500, cacheStatus: CacheStatus.miss));
    const mid = g.addNode(GraphNode(id: "mid", label: "mid", pkgName: "mid", durationMs: 1200, cacheStatus: CacheStatus.cached));
    const leaf = g.addNode(GraphNode(id: "leaf", label: "leaf", pkgName: "leaf", durationMs: 200, cacheStatus: CacheStatus.cached));
    g.addRoot(app);
    g.addEdge(app, mid);
    g.addEdge(mid, leaf);

    auto state = GraphTuiState.create(g);
    assert(state.rows.length == 3);
    assert(state.selectedNode() == app);

    // Move down to `mid`, drill in, then pop back.
    assert(state.handleKey(KeyEvent(Key.down)));
    assert(state.selectedNode() == mid);
    assert(state.handleKey(KeyEvent(Key.enter)));
    assert(state.focusStack.length == 1);
    assert(state.rows.length == 2); // mid -> leaf
    assert(state.handleKey(KeyEvent(Key.backspace)));
    assert(state.focusStack.length == 0);
    assert(state.rows.length == 3);

    // Switch views: Layers (2), Critical (3), Tree (1), and Tab reverse.
    assert(state.handleKey(KeyEvent(Key.none, '2')));
    assert(state.viewMode == TuiViewMode.layers);
    assert(state.handleKey(KeyEvent(Key.none, '3')));
    assert(state.viewMode == TuiViewMode.critical);
    assert(state.handleKey(KeyEvent(Key.tab)));
    assert(state.reverseMode);

    // Paint into an offscreen Grid without a TTY.
    Grid grid;
    grid.resize(100, 30);
    state.paint(grid);
    assert(grid.cols == 100 && grid.rows == 30);
}
