/**
The catalog: every page, in order, as $(B one flat table).

Not a class hierarchy and not design-by-introspection over modules. A page is a
pure view over $(REF GalleryState, state) — it appends a subtree to a `Builder`
and returns its root — so a plain array of function pointers says everything
there is to say, and lets the test sweep iterate the whole catalog without
naming a single page.

Adding a page is two lines: the module, and its row here.
*/
module registry;

import sparkles.input : PointerEvent;
import sparkles.ui.layout : Frame;
import sparkles.ui.widget : Builder, WidgetTree;

import keymap : GalleryCommand, GalleryScope;
import state : GalleryState;

// Each page's view is imported under its own name rather than by package.
// `import pages.welcome;` would introduce the symbol `pages`, which is what the
// catalog below is called — and the collision is a compile error, not a
// shadowing surprise.
import pages.components_page : componentsAnimating = animating,
    componentsClaimHits = claimHits,
    componentsOnActivate = handleActivate,
    componentsOnCommand = handleCommand,
    componentsOnPointer = handlePointer, componentsStep = step,
    componentsView = view;
import pages.decoration_page : decorationView = view;
import pages.effects_page : effectsView = view;
import pages.dock_page : dockOnCommand = handleCommand,
    dockClaimHits = claimHits, dockOnPointer = handlePointer, dockStep = step,
    dockView = view;
import pages.machines_page : machinesAnimating = animating,
    machinesOnActivate = handleActivate, machinesOnCommand = handleCommand,
    machinesClaimHits = claimHits, machinesStep = step, machinesView = view;
import pages.scrolling_page : scrollingOnCommand = handleCommand,
    scrollingClaimHits = claimHits, scrollingOnPointer = handlePointer,
    scrollingStep = step, scrollingView = view;
import pages.split_page : splitClaimHits = claimHits,
    splitOnCommand = handleCommand, splitView = view;
import pages.tree_page : treeClaimHits = claimHits,
    treeOnActivate = handleActivate,
    treeOnCommand = handleCommand, treeView_ = view;
import pages.layout_page : layoutOnCommand = handleCommand,
    layoutView = view;
import pages.overlays_page : overlaysClaimHits = claimHits,
    overlaysOnPointer = handlePointer, overlaysView = view;
import pages.primitives : primitivesView = view;
import pages.property_page : propertyClaimHits = claimHits,
    propertyOnActivate = handleActivate,
    propertyOnCommand = handleCommand, propertyStep = step,
    propertyView_ = view;
import pages.slots_page : slotsView = view;
import pages.themes_page : themesClaimHits = claimHits,
    themesOnActivate = handleActivate, themesView = view;
import pages.table_page : tableOnCommand = handleCommand, tableView = view;
import pages.terminal_page : terminalOnActivate = handleActivate,
    terminalClaimHits = claimHits, terminalOnCommand = handleCommand,
    terminalOnPointer = handlePointer,
    terminalStep = step, terminalView = view;
import pages.text_page : textClaimHits = claimHits, textOnCommand = handleCommand,
    textOnPointer = handlePointer, textView = view;
import pages.tracks_page : tracksOnCommand = handleCommand,
    tracksView = view;
import pages.welcome : welcomeView = view;
import pages.grid_page : gridOnCommand = handleCommand,
    gridView = view;

@safe:

/// One catalog entry.
struct Page
{
    /// The sidebar label. Also what `--page` matches, case-insensitively.
    string title;
    /// One line, shown beside the title in the header bar.
    string blurb;
    /// The view: appends a subtree to `b`, returns its root index.
    uint function(ref Builder b, in GalleryState s) @safe view;
    /**
    The page's keymap scope — its rows in
    $(REF galleryBindings, keymap), reachable only while the page shows and
    the keyboard is in the content region. `GalleryScope.always` for a page
    with no keys of its own. The status bar and the help panel render the
    scope's rows, so a page's bindings are described exactly once.
    */
    GalleryScope scope_ = GalleryScope.always;
    /**
    The page's dispatch for its own commands, or `null`. Returns `true` iff
    the command was the page's.

    The shell resolves the key against the one table (the page's scope
    outranks the shell's rows — the old "first refusal in the content
    region", now row order) and offers the command here; the lifelines a
    page must never claim (`Tab`, quit, `?`) are pinned by
    `ui_gallery.keymap.noPageMayClaimTheShellsLifelines`.
    */
    bool function(ref GalleryState s, GalleryCommand cmd, ubyte arg) @safe
        onCommand;

    /**
    What a completed press on one of the page's own hit ids does, or `null`.
    Returns `true` iff the id was the page's.

    The shell routes its own chrome first and then offers the id here, so a
    page can be interactive without the shell importing it to find out how.
    */
    bool function(ref GalleryState s, size_t hitId) @safe onActivate;

    /**
    The page's own pointer handling, or `null`. Returns `true` iff it consumed
    the event.

    Handed the tree and the frames the painter used, because an affordance that
    is grabbed — a scrollbar, a divider — needs its $(B painted rect) and the
    shell has no way to know which node that is. Offered before the shell's own
    hover/press routing, since a grab in flight outranks whatever the pointer
    happens to be passing over.
    */
    bool function(ref GalleryState s, in PointerEvent p, in WidgetTree tree,
        in Frame[] frames) @safe onPointer;

    /**
    The key that moves focus among the page's own focusables, from the
    content region, or `dchar.init` for a page with none. `ACC4`'s monochrome
    check walks it: every step must show the move without color.
    */
    dchar focusKey;

    /**
    Asks $(REF GalleryState.hits, state) for the page's hit blocks, or `null`
    for a page that stamps no ids (`INP27`). The shell calls it every frame
    the page shows, after beginning the registry's frame and before the view
    — which, being pure over the state, reads the blocks with `find`.
    */
    void function(ref GalleryState s) @safe claimHits;
}

/**
The catalog, in the order the sidebar lists it.

`immutable`, so a page cannot be added at runtime and the sweep's coverage is a
compile-time fact rather than a hope.
*/
static immutable Page[] pages = [
    Page("Welcome", "what this build is", &welcomeView),
    Page("Primitives", "the thirteen widget kinds", &primitivesView),
    Page("Layout", "sizing, spacing, alignment", &layoutView,
        GalleryScope.pageLayout, &layoutOnCommand),
    Page("Tracks", "the grid subset, resolved live", &tracksView,
        GalleryScope.pageTracks, &tracksOnCommand),
    Page("Text", "wrapping and measurement", &textView,
        GalleryScope.pageText, &textOnCommand,
        onPointer: &textOnPointer, claimHits: &textClaimHits),
    Page("Themes", "thirty-six built-ins, live", &themesView,
        onActivate: &themesOnActivate, claimHits: &themesClaimHits),
    Page("Slots", "the semantic colour vocabulary", &slotsView),
    Page("Decoration", "box and text chrome", &decorationView),
    Page("Effects", "subtree effects, tier by tier", &effectsView),
    Page("Grid", "Cartesian backdrop, lines and dots", &gridView,
        GalleryScope.pageGrid, &gridOnCommand),
    Page("Components", "the application chrome", &componentsView,
        GalleryScope.pageComponents, &componentsOnCommand,
        &componentsOnActivate, &componentsOnPointer,
        claimHits: &componentsClaimHits),
    Page("Tree", "data, interaction, view", &treeView_,
        GalleryScope.pageTree, &treeOnCommand, &treeOnActivate,
        claimHits: &treeClaimHits),
    Page("Property tree", "one value, reflected", &propertyView_,
        GalleryScope.pageProperty, &propertyOnCommand, &propertyOnActivate,
        claimHits: &propertyClaimHits),
    Page("Table", "one grid, two views", &tableView,
        GalleryScope.pageTable, &tableOnCommand),
    Page("Scrolling", "one thumb formula", &scrollingView,
        GalleryScope.pageScrolling, &scrollingOnCommand, null,
        &scrollingOnPointer, claimHits: &scrollingClaimHits),
    Page("State", "the interaction machines", &machinesView,
        GalleryScope.pageMachines, &machinesOnCommand, &machinesOnActivate,
        null, 'f', &machinesClaimHits),
    Page("Split", "a divider between two panes", &splitView,
        GalleryScope.pageSplit, &splitOnCommand, claimHits: &splitClaimHits),
    Page("Dock", "panes as a value", &dockView,
        GalleryScope.pageDock, &dockOnCommand, null, &dockOnPointer, 'f',
        &dockClaimHits),
    Page("Overlays", "anchored, out of flow, on top", &overlaysView,
        onPointer: &overlaysOnPointer, claimHits: &overlaysClaimHits),
    Page("Terminal", "a shell as a widget", &terminalView,
        GalleryScope.pageTerminal, &terminalOnCommand, &terminalOnActivate,
        &terminalOnPointer, claimHits: &terminalClaimHits),
];

/// The Property page's index — the shell needs it by name: its live filter
/// consumes typed text, and the seam is checked before command resolution.
enum size_t propertyPageIndex = () {
    foreach (i, ref p; pages)
        if (p.title == "Property tree")
            return i;
    assert(0, "the Property page left the catalog");
}();

/// The Overlays page's index: an open menu there takes Escape first.
enum size_t overlaysPageIndex = () {
    foreach (i, ref p; pages)
        if (p.title == "Overlays")
            return i;
    assert(0, "the Overlays page left the catalog");
}();

/// The Dock page's index: its own container composes the pointer shape
/// while the pointer is over it (`INP29`).
enum size_t dockPageIndex = () {
    foreach (i, ref p; pages)
        if (p.title == "Dock")
            return i;
    assert(0, "the Dock page left the catalog");
}();

/// The Terminal page's index — the shell needs it by name: keyboard capture
/// applies only while that page shows, and no other page is special.
enum size_t terminalPageIndex = () {
    foreach (i, ref p; pages)
        if (p.title == "Terminal")
            return i;
    assert(0, "the Terminal page left the catalog");
}();

/// Advances whatever the showing page animates, and says whether it wants
/// another frame. The shell owns the clock, so a page cannot read one.
bool stepPage(ref GalleryState s, int dtMs)
{
    propertyStep(s, dtMs);
    machinesStep(s, dtMs);
    scrollingStep(s, dtMs);
    componentsStep(s, dtMs);
    dockStep(s, dtMs);
    terminalStep(s, dtMs);
    return machinesAnimating(s) || componentsAnimating(s)
        // `SCV14`: the Property page's tree gliding or flinging.
        || (s.page == propertyPageIndex && s.prop.tv.scroll.vAxis.motion.active);
}

/// Claims the showing page's hit blocks (`Page.claimHits`): what the shell
/// does each frame, and what a test that builds a page view alone does first.
void claimPageHits(ref GalleryState s)
{
    if (pages[s.page].claimHits !is null)
        pages[s.page].claimHits(s);
}

/// The index of the page `name` refers to — a title prefix (case-insensitive)
/// or a 1-based number — or `0` when nothing matches, which is `Welcome` and
/// therefore a safe answer for a typo on the command line.
size_t pageIndexOf(scope const(char)[] name)
{
    import std.ascii : isDigit;
    import std.algorithm : startsWith;
    import std.conv : to;
    import sparkles.base.text.case_text : unicodeLower;

    if (name.length == 0)
        return 0;

    if (name.length <= 2 && name[0].isDigit)
    {
        const n = name.to!size_t;
        return n >= 1 && n <= pages.length ? n - 1 : 0;
    }

    const wanted = name.unicodeLower;
    foreach (i, ref p; pages)
        if (p.title.unicodeLower.startsWith(wanted))
            return i;
    return 0;
}

// ---------------------------------------------------------------------------
// Tests — the catalog sweep. Every assertion here holds for every page that
// will ever be added, which is the reason the registry is a table.
// ---------------------------------------------------------------------------

@("ui_gallery.registry.everyPageIsNamedAndDistinct")
@safe unittest
{
    bool[string] seen;
    foreach (ref p; pages)
    {
        assert(p.title.length > 0, "a page needs a title — it is the nav label");
        assert(p.blurb.length > 0, "a page needs a blurb — it is the header line");
        assert(p.view !is null);
        assert(p.title !in seen, "two pages share a title: " ~ p.title);
        seen[p.title] = true;
        assert((p.scope_ == GalleryScope.always) == (p.onCommand is null),
            "a page's keymap scope and its command dispatch come together: "
            ~ p.title);
    }
}

@("ui_gallery.registry.everyPageBuilds")
@safe unittest
{
    import sparkles.ui.geometry : Constraints, Size;
    import sparkles.ui.layout : layout;

    // Three surfaces: the conventional terminal, a large window, and one small
    // enough to be hostile. A page that only works at 80×24 is a page that
    // breaks the first time someone splits their terminal.
    static immutable Size[] surfaces = [Size(80, 24), Size(120, 40), Size(40, 10)];

    foreach (ref p; pages)
        foreach (surface; surfaces)
        {
            GalleryState s;
            s.surface = surface;

            auto b = Builder();
            const root = p.view(b, s);
            auto tree = b.finish(root);
            assert(tree.nodes.length > 0, p.title ~ " built an empty tree");
            assert(root < tree.nodes.length);

            auto frames = layout(tree,
                Constraints(maxW: s.contentWidth, maxH: s.contentHeight));
            assert(frames.length == tree.nodes.length);
        }
}

@("ui_gallery.registry.everyPageFitsThePaneWidth")
@safe unittest
{
    import sparkles.ui.geometry : Constraints, Size;
    import sparkles.ui.layout : layout;
    import sparkles.ui.widget : Visibility;

    // Horizontal overflow is a defect: the content pane does not scroll
    // sideways, so anything past the right edge is simply lost. Vertical
    // overflow is not — that is what the scroll view is for.
    foreach (ref p; pages)
    {
        GalleryState s;
        s.surface = Size(80, 24);
        const pane = s.contentWidth;

        auto b = Builder();
        auto tree = b.finish(p.view(b, s));
        auto frames = layout(tree, Constraints(maxW: pane, maxH: s.contentHeight));

        // "Nothing crosses the edge unless a `clipX` ancestor put it there."
        // The clip state is carried down rather than tested per frame, because
        // content that is deliberately clipped — an unwrapped run, a tree dump
        // — is *supposed* to extend past its container.
        void walk(uint n, bool clipped)
        {
            const node = tree.nodes[n];
            if (node.visibility == Visibility.collapsed)
                return;
            if (!clipped)
                assert(frames[n].rect.right <= pane,
                    p.title ~ " overflows the pane horizontally");
            foreach (c; node.children)
                walk(c, clipped || node.clipX);
        }

        walk(tree.root, false);
    }
}

@("ui_gallery.registry.pageIndexOf")
@safe unittest
{
    assert(pageIndexOf("") == 0);
    assert(pageIndexOf("welcome") == 0);
    assert(pageIndexOf("WEL") == 0);
    assert(pageIndexOf("1") == 0);

    // Out of range and unknown both land on the first page rather than
    // failing the run: `--page` is a convenience, not a contract.
    assert(pageIndexOf("99") == 0);
    assert(pageIndexOf("nonsense") == 0);
}
