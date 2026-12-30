/**
Everything the gallery knows, as $(B one value).

Every field is a Regular value advanced by transformation — `s.focus =
s.focus.next(order)`, never `s.focus.moveNext()` — because that is what the
toolkit's state level is for (`docs/specs/ui/state-machines.md`) and what makes
the recorded tests able to script an event sequence and then assert on the
result. A page never owns state; it reads this and returns a subtree.

Hit ids are issued by one registry ($(LREF GalleryState.hits), `INP27`) under
named keys rather than chosen by hand, so two regions cannot mint the same id
and a page's ids do not renumber when another page grows.
*/
module state;

import sparkles.base.term_color : ColorDepth;
import sparkles.ui.emulators : capabilitiesOf, Emulator;
import sparkles.ui.tokens : capabilitiesOf, meet, Profile, TargetCapabilities;
import sparkles.wired.policy : AnyFormat, CaseStyle, resolveCaseStyle, WireCase,
    wireNames;
import sparkles.ui.image : ImageHandle;
import sparkles.ui.overlay.policy : DismissReason, OutsidePress;
import sparkles.input : InputCapabilities, Key;
import sparkles.ui.geometry : Size;
import sparkles.ui.hit_ids : HitKey, HitRegistry;
import sparkles.ui.lantern : LanternState;
import sparkles.ui.components.editor : DragSelection;
import sparkles.ui.editor.field : EditorFieldOf;
import sparkles.ui.editor.prose : ProseContext;
import sparkles.ui.components.scroll_view : ScrollbarAnim, ScrollView;
import sparkles.ui.components.dock : DockContainer, PaneId;
import sparkles.ui.components.tree_view : TreeViewState;
import sparkles.ui.state : CaptureState, DisclosureState, FocusState,
    HoverState, PressState, Axis, ScrollbarState, Selection, SplitState,
    Timeline;
import sparkles.ui.components.grid_backdrop : GridPreset;
import sparkles.ui.theme : Theme;
import sparkles.ui.themes : builtinThemes;
import sparkles.ui.widget : Align, Visibility;
import sparkles.ui.wrap : TextWrap;
import sparkles.ui_app.backend : Backend;

import property_subject : PropertyDemo;

@safe:

/**
The built-in themes in a $(B fixed order), by their canonical names.

`builtinThemes` is an associative array carrying alias spellings
(`tokyonight` beside `tokyo-night`), so it is neither ordered nor one entry per
theme — and a browser that cycles with `]` needs both. This is the catalog's
ordering, stated once.
*/
/// The theme file `--theme` named, loaded once at startup (`FMT`); `null`
/// when the theme is a built-in. One per process, like the command line.
immutable(Theme)* fileTheme;

static immutable string[] themeNames = [
    "one-dark-pro", "dracula", "nord", "monokai",
    "github-dark", "github-light", "github-dark-dimmed",
    "tokyo-night", "solarized-dark", "solarized-light",
    "catppuccin-mocha", "catppuccin-macchiato", "catppuccin-frappe",
    "catppuccin-latte", "gruvbox-dark-hard", "gruvbox-light-hard",
    "ayu-dark", "ayu-light", "ayu-mirage",
    "rose-pine", "rose-pine-moon", "rose-pine-dawn",
    "night-owl", "night-owl-light", "everforest-dark", "everforest-light",
    "synthwave-84", "kanagawa-wave", "vesper", "poimandres",
    "min-dark", "min-light", "material-theme-darker", "material-theme-lighter",
    "dark-plus", "light-plus",
];

/// Which half of the shell the keyboard is driving. Tab moves between them, so
/// a terminal with no mouse reaches everything.
enum Region : ubyte
{
    nav,     /// the page list
    content, /// the page itself
}

/**
The shell's hit keys (`INP27`). Every id the gallery stamps is issued by
$(LREF GalleryState.hits) under a key like these; a page declares its own
beside its view and claims them in its `claimHits` hook.
*/
enum HitKey navKey = HitKey("gallery.nav");                /// the sidebar's page rows, by page index
enum HitKey contentBarKey = HitKey("gallery.content-bar"); /// the content pane's scrollbar
enum HitKey inspectorBarKey = HitKey("gallery.inspector-bar"); /// the inspector panel's scrollbar

/// Element keys (`Widget.key`) for state that must survive a rebuild.
enum size_t keyContentScroll = 101; ///
enum size_t keyNavScroll = 102;     ///
enum size_t keyTermPane = 103;      /// the Terminal page's pane rect, for `paint`
enum size_t keyInspScroll = 104;    /// the inspector panel's viewport

/// The Layout page's live knobs.
struct LayoutDemo
{
    int widthMode;      /// 0 fit · 1 grow · 2 fixed · 3 percent
    int fixedCells = 12; /// the `fixed`/`percent` value
    Align alignX;   ///
    Align alignY;   ///
    int gap = 1;        ///
    int padding = 1;    ///
    Visibility third;   /// the third band's visibility — hidden vs collapsed
}

/// The Text page's live knobs.
struct TextDemo
{
    int width = 34;         /// the wrap column
    TextWrap wrap = TextWrap.greedy; /// highlighted mode (all three are shown)
    int hangIndent = 2;     ///
    /// The editable note, laid out as the target sets prose.
    EditorFieldOf!ProseContext note;
    /// It was given its text.
    bool noteBegun;
    /// Whether typed keys go to it.
    bool editing;
    /// A press selecting in it.
    DragSelection drag;
}

/// The Tracks page's live knobs.
struct TracksDemo
{
    size_t preset;  /// index into the page's own spec presets
    int avail = 48; /// the width the tracks are resolved against
}

/// The Table page's live state: which glyph preset shows, the toggles, and
/// the framed demo's scroll offsets (the component clamps them to the real
/// overflow, so the page only accumulates).
struct TableDemo
{
    size_t preset;        /// index into `builtinPresetNames`
    bool rowRules = true; /// `TableProps.rowSeparators`
    bool stubCol;         /// `TableProps.headerCols: 1` — the heavy stub rule
    int scrollX;          /// the framed demo's horizontal offset
    int scrollY;          /// ditto, vertical
}

/// The Grid page's live fixture.
struct GridDemo
{
    GridPreset preset; /// cycles through the three named fixtures
}

/// The Tree page's live state: the shared interaction layer
/// (`sparkles.ui.components.tree_view`), keyed by the arena index — the demo
/// tree is static, so the index IS the node's identity.
struct TreeDemo
{
    TreeViewState!uint tv; ///
    alias tv this;         /// ditto
}

/// The state-machine page's live tiles.
struct MachinesDemo
{
    Selection!int selection;    ///
    Timeline pulse;             ///
    CaptureState capture;       ///
    DisclosureState!size_t folds; ///
}

/// The most terminal tabs the page will hold at once.
enum size_t maxTerms = 8;

/**
One terminal tab, as the $(B page) sees it: identity, liveness, label. The
`TerminalView` instance itself lives outside this value — it is non-copyable
and pointer-pinned — keyed by `id`, which is minted once and never reused, so
a tab's hit key (`tabKey(id)`, `"gallery.terminal.tab"`) survives its
neighbours closing.
*/
struct TermTab
{
    uint id;             /// stable identity; 0 = empty slot
    bool exited;         /// the shell ended (held per the exit policy)
    int exitStatus = -1; /// meaningful once `exited`
    char[24] label = ' '; /// OSC title, truncated — else "shell N"
    ubyte labelLen;      ///

    /// The label as text.
    const(char)[] labelText() const scope return pure nothrow @nogc
        => label[0 .. labelLen];

    /// Overwrites the label, truncating at the buffer.
    void setLabel(scope const(char)[] text) scope pure nothrow @nogc
    {
        const n = text.length < label.length ? text.length : label.length;
        label[0 .. n] = text[0 .. n];
        labelLen = cast(ubyte) n;
    }
}

/**
The Terminal page's tab strip, VSCode-shaped: spawn appends and activates,
close compacts $(B without renumbering identities), and the keyboard-capture
flag decides whether the shell or the pty owns the keys. Spawning itself —
a pty, a process — cannot happen here (pages are pure views over state), so
the page raises `spawnRequested`/`closeRequested` and the component's frame
glue consumes them.
*/
struct TermsState
{
    TermTab[maxTerms] tabs; ///
    size_t count;           /// `tabs[0 .. count]` are present
    size_t active;          /// index into the live prefix
    bool focused;           /// exclusive keyboard capture is on
    bool keepExited;        /// the exit-policy toggle: hold clean exits too
    uint nextId = 1;        /// monotonic — ids are never reused
    bool spawnRequested;    /// the page asked for a new terminal
    int closeRequested = -1; /// tab index to close, -1 for none
    ushort paneCols;        /// the pane rect at the last paint, in cells —
    ushort paneRows;        /// next frame's grid follow reads it
    ushort paneX;           /// …and its origin, for pane-relative pointer
    ushort paneY;           /// forwarding (the wheel has no frames in hand)
    long sbTotal;           /// the active tab's scrollback: history + screen,
    long sbLen;             /// the viewport's rows,
    long sbOffset;          /// and its offset — mirrored so the page can draw

    /// Whether any tab exists / another one fits.
    bool any() const scope pure nothrow @nogc => count > 0;
    /// ditto
    bool full() const scope pure nothrow @nogc => count >= maxTerms;

    /// Appends and activates a tab, minting its identity. Returns the new
    /// tab's id, or 0 when the strip is full.
    uint spawn() scope pure nothrow @nogc
    {
        if (full)
            return 0;
        auto t = TermTab(id: nextId++);
        char[16] buf = void;
        const n = labelOf(buf, "shell ", t.id);
        t.setLabel(buf[0 .. n]);
        tabs[count] = t;
        active = count;
        count++;
        return t.id;
    }

    /// Removes the tab at `i`, compacting the prefix — every surviving tab
    /// keeps its id (and so its hit id). The active tab follows its slot;
    /// closing the last tab drops keyboard capture with it.
    void close(size_t i) scope pure nothrow @nogc
    {
        if (i >= count)
            return;
        foreach (j; i .. count - 1)
            tabs[j] = tabs[j + 1];
        count--;
        tabs[count] = TermTab.init;
        if (active > i || active >= count)
            active = active > 0 ? active - 1 : 0;
        if (count == 0)
            focused = false;
    }

    /// Moves the active tab by `dir` (±1), wrapping.
    void cycle(int dir) scope pure nothrow @nogc
    {
        if (count < 2)
            return;
        active = (active + count + (dir < 0 ? count - 1 : 1)) % count;
    }
}

private size_t labelOf(scope char[] buf, string prefix, uint n) @safe pure nothrow @nogc
{
    import sparkles.base.buffer : SharedBuffer;
    import sparkles.base.text.writers : writeInteger;

    SharedBuffer!(char, 24) w;
    w ~= prefix;
    writeInteger(w, n);
    const len = w[].length < buf.length ? w[].length : buf.length;
    buf[0 .. len] = w[][0 .. len];
    return len;
}

/**
What the live frame is painted for (`CAP5`): the host's own declaration, or a
documented profile it is narrowed to. Declaration order runs from the widest
to the narrowest, so a `--profile` ceiling admits itself and every member
after it — `--profile enhanced` offers `enhanced` and `baseline`, and nothing
the terminal was not started with.

The profile members are `sparkles.ui.tokens.Profile`'s, by name (checked
below); `native` is the one thing a profile cannot say — no narrowing at all.
*/
enum ProfileChoice : ubyte
{
    native,   /// the host's declaration as it is
    full,     /// narrowed to `Profile.full`
    enhanced, /// narrowed to `Profile.enhanced`
    baseline, /// narrowed to `Profile.baseline`
}

static foreach (m; __traits(allMembers, Profile))
    static assert(__traits(hasMember, ProfileChoice, m),
        "ProfileChoice must name every Profile: " ~ m);

/// The documented profile a choice narrows to — `native` narrows to none.
Profile profileOf(ProfileChoice c) @safe pure nothrow @nogc
in (c != ProfileChoice.native)
{
    final switch (c)
    {
        case ProfileChoice.native: assert(0);
        static foreach (m; __traits(allMembers, Profile))
            case __traits(getMember, ProfileChoice, m):
                return __traits(getMember, Profile, m);
    }
}

/// The kebab-case names the header and the command line spell choices with.
alias profileChoiceNames = wireNames!(AnyFormat, ProfileChoice,
    resolveCaseStyle!(AnyFormat, ProfileChoice));

/**
Which measured emulator the frame previews (`CAP10`), if any: `none`, or one
member per `sparkles.ui.emulators.Emulator`, by name. Unlike the profile it is
fixed for the run — presets are a partial order, so there is no "next" one to
step to — and the profile switch narrows within it.
*/
mixin(() {
    string s = "@WireCase(CaseStyle.kebabCase)\nenum EmulatorChoice : ubyte { none";
    foreach (m; __traits(allMembers, Emulator))
        s ~= ", " ~ m;
    return s ~ " }";
}());

/// The preset a choice names — `none` names none.
Emulator emulatorOf(EmulatorChoice c) @safe pure nothrow @nogc
in (c != EmulatorChoice.none)
    => cast(Emulator)(c - 1);

/// The kebab-case names the header and the command line spell presets with.
alias emulatorChoiceNames = wireNames!(AnyFormat, EmulatorChoice,
    resolveCaseStyle!(AnyFormat, EmulatorChoice));

/**
What a frame is painted for at profile `p` inside preset `e` — the two met,
so each can only take away from the other.
*/
TargetCapabilities narrowingOf(Profile p, EmulatorChoice e) @safe pure nothrow @nogc
    => e == EmulatorChoice.none ? capabilitiesOf(p)
        : meet(capabilitiesOf(p), capabilitiesOf(emulatorOf(e)));

/// Ditto, for the live choice: `native` is the preset alone. `native` with no
/// preset is no narrowing at all, and has no answer here.
TargetCapabilities narrowingOf(ProfileChoice p, EmulatorChoice e) @safe pure nothrow @nogc
in (p != ProfileChoice.native || e != EmulatorChoice.none)
    => p == ProfileChoice.native ? capabilitiesOf(emulatorOf(e))
        : narrowingOf(profileOf(p), e);

@("ui_gallery.state.emulatorChoiceMirrorsEmulator")
@safe pure nothrow @nogc unittest
{
    static foreach (m; __traits(allMembers, Emulator))
        assert(emulatorOf(__traits(getMember, EmulatorChoice, m))
            == __traits(getMember, Emulator, m));
    assert(emulatorChoiceNames[EmulatorChoice.appleTerminal] == "apple-terminal");
    // The profile only takes away from the preset.
    const kitty = narrowingOf(ProfileChoice.native, EmulatorChoice.kitty);
    const kittyEnhanced = narrowingOf(ProfileChoice.enhanced, EmulatorChoice.kitty);
    assert(kitty.colorDepth == ColorDepth.trueColor && kitty.clipboard);
    assert(kittyEnhanced.colorDepth == ColorDepth.ansi256 && !kittyEnhanced.clipboard);
}

/// The whole application, as one value.
struct GalleryState
{
    // ── navigation ──────────────────────────────────────────────────────────
    size_t page;      /// index into `registry.pages`
    Region region = Region.nav; /// which half the keyboard drives
    /// The key guide (`?`, the lantern): its panel and any sequence in flight.
    LanternState lantern;
    bool inspectorOpen; /// the `|` side panel — the showing page, inspected
    /// The inspector panel's tree state: disclosure (default: everything
    /// open — the dump-it-all spirit) + the click-selected row, keyed by
    /// the inspected tree's arena index.
    TreeViewState!uint insp = TreeViewState!uint(
        DisclosureState!uint.allOpen);

    // ── theming ─────────────────────────────────────────────────────────────
    size_t themeIndex = 7; /// `tokyo-night` — the shared default (`CLI3`)
    /// Whether the theme is the file `--theme` loaded ($(LREF fileTheme))
    /// rather than a built-in; cleared once a built-in is chosen.
    bool useFileTheme;

    // ── capability profile (`CAP5`) ─────────────────────────────────────────
    /// The widest choice the switch may reach — `--profile`, else `native`.
    ProfileChoice profileCeiling;
    /// What the frame is painted for now; never wider than the ceiling.
    ProfileChoice profile;
    /// The measured emulator previewed (`--emulator`), fixed for the run.
    EmulatorChoice emulator;

    // ── shared machines ─────────────────────────────────────────────────────
    /**
    The gallery's one hit-id registry (`INP27`). The shell begins its frame
    at the top of `Gallery.view` and claims its own keys and the showing
    page's (`Page.claimHits`) before any view reads them; views stamp
    `s.hits.find(key)[i]`, handlers decode with `contains`/`indexOf`.
    */
    HitRegistry hits;
    FocusState focus;    ///
    HoverState hover;    ///
    PressState press;    ///
    CaptureState capture; ///
    /// The page's height at the last measurement, so a key handler — which has
    /// no builder — can clamp against the same number the thumb came from.
    int contentRows;
    Timeline toast;      /// the transient "theme: nord" notice
    string toastText;    /// ditto
    bool hasFrameClock;  /// ditto — see `toastConfigFor`

    /// The Primitives page's specimen image (`IMG3`) — registered once by the
    /// shell, which is the side that has a host to bind the registry to. Null
    /// until then, and a null handle is exactly what `IMG4` degrades on, so
    /// the page reads the same either way.
    ImageHandle sampleImage;

    // ── page-local ──────────────────────────────────────────────────────────
    LayoutDemo layoutDemo;   ///
    TextDemo textDemo;       ///
    TracksDemo tracksDemo;   ///
    TableDemo tableDemo;     ///
    GridDemo gridDemo;       ///
    TreeDemo treeDemo;       ///
    PropertyDemo prop;       /// the Property page's subject + tree + history
    MachinesDemo machines;   ///
    SplitState split = SplitState(24); ///
    /// The Dock page's live container: a sidebar beside a tabbed group of
    /// two documents. Its own, so dragging a tab here cannot disturb the
    /// shell's own panes.
    DockContainer dock;
    /// The Overlays page's container: a narrow files pane beside a preview,
    /// its own for the same reason (`POP8`).
    DockContainer overlayDock;
    /// ditto — the pane the container routed the last completed click to,
    /// `0` for none, and the menu item that click landed on, if any.
    PaneId overlayClickPane;
    /// ditto — an index into the page's items, `size_t.max` for none
    size_t overlayClickItem = size_t.max;
    /// ditto — whether the actions menu is open, why it last closed (`DSM2`),
    /// and its outside-press machine (`DSM4`).
    bool overlayMenuOpen = true;
    /// ditto
    DismissReason overlayMenuClosed;
    /// ditto
    OutsidePress overlayOutside;
    /// ditto — opened since the last frame was painted, so no press can yet
    /// count as outside it (`DSM9`)
    bool overlayMenuFresh;
    /// The held left press was the menu's (spent), not the dock's: only
    /// then is its release the menu's too.
    bool overlayPressSpent;
    /// The menu item the held left press began on, `size_t.max` for none:
    /// a release chooses an item only when its press began on it.
    size_t overlayPressItem = size_t.max;
    /// The Escape that closed the menu is still held: its auto-repeat is
    /// the menu's, not the shell's quit.
    bool overlayEscapeHeld;
    /// Which key that was: only its own release ends the hold.
    Key overlayEscapeKey;
    /// ditto — a press began on the actions button
    bool overlayButtonArmed;
    /// ditto — the left press in flight began on the demo, so its release
    /// is the demo's wherever it lands
    bool overlayPressInDemo;
    /// ditto — the last painted frame showed the menu: its page was up and
    /// its anchor in view
    bool overlayMenuShown;
    /// ditto — the menu is open but the last painted frame hid it (its
    /// anchor scrolled out of view): no item of it is on screen
    bool overlayMenuHidden;
    size_t themeListTop;     /// first visible row of the theme browser
    size_t componentsTab;    /// the Components page's active tab
    size_t componentsAction = size_t.max; /// …and its last activated segment
    /// The Scrolling page's own viewport — a second `ScrollView` over a
    /// second document, so a reader can grab one without the other moving.
    ScrollView demoView = ScrollView(
        vAnim: ScrollbarAnim(percent: 0), hAnim: ScrollbarAnim(percent: 0));
    /// The Components page's four formula specimens. Unlike a screenshot of
    /// four offsets, each is a real machine: hover and grab demonstrate the
    /// same contract as the live scroll view below them.
    ScrollView[4] componentBars = [
        ScrollView(v: ScrollbarState(Axis.y, 0)),
        ScrollView(v: ScrollbarState(Axis.y, 47)),
        ScrollView(v: ScrollbarState(Axis.y, 94)),
        ScrollView(v: ScrollbarState(Axis.y, 47)),
    ];
    /// The Components page's live `scrollView` specimen, separate from its
    /// formula bars so grabbing a catalog sample cannot move the document.
    ScrollView chromeView = ScrollView(
        vAnim: ScrollbarAnim(percent: 0), hAnim: ScrollbarAnim(percent: 0));
    /**
    The terminal pane's scrollback bar. The machine gives the bar its grab,
    capture arbitration and hover-expand easing — but ghostty owns the real
    offset, so each frame the shell applies this machine's intent as a
    viewport delta and mirrors the truth back (`syncTerminals`).
    */
    ScrollView termView = ScrollView(
        vAnim: ScrollbarAnim(percent: 0), hAnim: ScrollbarAnim(percent: 0));
    /// The panel body's height at the last measurement — `contentRows`'s twin,
    /// for the same reason: the clamp and the thumb must share one number.
    int inspectorRows;
    TermsState terms;        /// the Terminal page's tab strip
    /// `--term-tab-glyphs`: the mini tab list's position glyphs, one grapheme
    /// per position. Empty = the circled-number series (or ASCII digits when
    /// the theme says no unicode).
    string termTabGlyphs;

    // ── what the dock arranged ──────────────────────────────────────────────
    /**
    The side panes' widths $(B as arranged) — the dock container owns the
    extents (and their drag), the shell mirrors them here each frame so the
    pages' pure views can read a width without knowing a dock exists. They
    start at the nominal widths and keep their last value while a pane is
    hidden, so a pane comes back at the width it was dragged to.
    */
    int navCols = navWidth;
    /// ditto
    int inspCols = inspectorWidth;

    // ── what the host told us ───────────────────────────────────────────────
    Size surface = Size(80, 24); ///
    Backend backend;             ///
    /// Pixel width/height of one GUI cell, or zero on cell/recording targets.
    /// These convert the GUI's precise pointer back to cells for widget hits
    /// while scrollbars retain its device coordinate.
    int guiCellW;
    /// ditto
    int guiCellH;
    /// Current GUI pointer y in device pixels, or `int.min` on cell targets.
    int guiPointerY = int.min;
    /// ditto
    int guiPointerX = int.min;
    InputCapabilities caps;      ///

    /// The theme every slot on every page resolves against.
    ref immutable(Theme) theme() const scope
        => useFileTheme && fileTheme !is null ? *fileTheme : builtinThemes[themeNames[themeIndex]];

    /// The active theme's name, for the header.
    string themeName() const scope
        => useFileTheme && fileTheme !is null ? fileTheme.name : themeNames[themeIndex];

    /// `true` iff the target can hover — the one predicate that gates every
    /// pointer-only affordance. Consulted where an affordance is $(I drawn), so
    /// a bar that is not drawn is automatically not hit-testable.
    bool pointerAffordances() const scope => caps.hover;

    /// The content pane's height in rows, given the shell's chrome. One
    /// definition, because the scroll clamp and the viewport must agree.
    int contentHeight() const scope
    {
        const h = surface.height - shellChromeRows;
        return h > 1 ? h : 1;
    }

    /**
    Whether the page list is showing.

    Below the threshold the sidebar is more than a third of the surface and the
    catalog becomes unreadable, so it yields — the pages are still reachable by
    `←`/`→` and by number, which is why hiding it costs nothing. A reader who
    wants it back on a narrow terminal presses `n`.

    The inspector panel counts against the width: on a surface that cannot
    carry both, the sidebar yields first — the panel was asked for explicitly
    just now, the sidebar merely defaults on. A pin still outranks the panel.
    */
    bool navVisible() const scope
        => navPinned || surface.width
            - (inspectorVisible ? inspectorWidth + 1 : 0) >= navMinSurface;

    /// ditto — `n` forces the sidebar on regardless of width.
    bool navPinned;

    /**
    Whether the inspector panel is showing: toggled open $(B and) wide enough.

    The same yield-below-a-threshold shape as the sidebar, and the two resolve
    without circularity because the panel defers to the $(I pin), not to
    `navVisible`: an explicitly pinned sidebar keeps its cells and the panel
    waits for a wider surface.
    */
    bool inspectorVisible() const scope
        => inspectorOpen && surface.width
            - (navPinned ? navWidth + 1 : 0) >= inspectorMinSurface;

    /**
    The content pane's width: the surface less the sidebar, the inspector
    panel, the gaps beside them, and the scroll gutter.

    The gutter is subtracted $(B whether or not) a scrollbar is showing. A pane
    that widened when its content happened to fit would reflow every paragraph
    the moment a page crossed the scroll threshold — text jumping sideways as
    you scroll into it is worse than one permanently unused column.
    */
    int contentWidth() const scope
    {
        const w = surface.width - (navVisible ? navCols + 1 : 0)
            - (inspectorVisible ? inspCols + 1 : 0) - scrollGutter;
        return w > 8 ? w : 8;
    }
}

/// The id `key`'s block holds at `index` this frame, `0` when the key is not
/// issued: what a pure view stamps and a hover test compares.
size_t hitOf(in GalleryState s, HitKey key, size_t index = 0) pure nothrow @nogc
    => s.hits.find(key)[index];

/// The rows the shell's own chrome occupies: header, footer, and the blank
/// separator between the body and the footer.
enum int shellChromeRows = 3;

/// The sidebar's width in cells.
enum int navWidth = 22;

/// The columns reserved beside the content for the scrollbar: the bar itself
/// and one cell of separation. Always reserved — see `GalleryState.contentWidth`.
enum int scrollGutter = 2;

/// The narrowest surface that still carries the sidebar. Below it the list
/// yields the width — see `GalleryState.navVisible`.
enum int navMinSurface = 60;

/// The inspector panel's width in cells — `navWidth`'s opposite number, sized
/// for a dump line rather than a page title.
enum int inspectorWidth = 42;

/// The narrowest surface (after a pinned sidebar's cells) that still carries
/// the inspector panel — see `GalleryState.inspectorVisible`. At exactly this
/// width the content pane keeps 15 cells, which is cramped but legible.
/// (The visibility thresholds stay in terms of the $(B nominal) widths even
/// though the dock lets a reader drag the real ones — a threshold that moved
/// with the drag would make a pane vanish by being widened.)
enum int inspectorMinSurface = 60;

/// The dock's drag floors: no divider drag squeezes a pane below these.
enum int navMinCols = 12;
/// ditto — the page keeps a readable column whatever the side panes do.
enum int contentMinCols = 24;
/// ditto
enum int inspMinCols = 24;

/**
How long a toast holds — which depends on whether the target has a frame clock.

A window paces frames and can time the notice out. A terminal wakes on input
and reports `frameSeconds == 0`, so a timed hold there would never elapse and
the toast would stay up forever. `holdUntilDismissed` is the machine's own name
for that case: the next event ends it. One notice, two targets, no timer
invented for the target that has none.
*/
Timeline.Config toastConfigFor(bool hasFrameClock) @safe pure nothrow @nogc
    => hasFrameClock
        ? Timeline.Config(holdMs: 1500)
        : Timeline.Config(holdUntilDismissed: true);

@("ui_gallery.state.themeNamesAreCanonicalAndComplete")
@safe unittest
{
    // Every name resolves, and none is an alias spelling of another entry —
    // a browser that cycled through aliases would show `tokyo-night` twice.
    assert(themeNames.length == 36);
    bool[string] seen;
    foreach (n; themeNames)
    {
        const t = n in builtinThemes;
        assert(t !is null, "themeNames must name a built-in: " ~ n);
        assert(t.name !in seen, "a theme appears twice: " ~ t.name);
        seen[t.name] = true;
    }
}

@("ui_gallery.state.defaultThemeMatchesTheSharedDefault")
@safe unittest
{
    // The gallery starts on the same theme every other application does
    // (`CLI3`), so `--theme` with no argument is not a surprise.
    import sparkles.ui_app.gui_options : defaultTheme;

    const s = GalleryState.init;
    assert(s.themeName == defaultTheme);
    assert(s.theme.name == "tokyo-night");
}

@("ui_gallery.state.paneGeometryIsClampedNotNegative")
@safe unittest
{
    // A terminal can be smaller than the chrome. The panes must stay positive
    // rather than handing the layout engine a negative extent.
    GalleryState s;
    s.surface = Size(10, 2);
    assert(s.contentHeight >= 1);
    assert(s.contentWidth >= 8);

    s.surface = Size(120, 40);
    assert(s.contentHeight == 40 - shellChromeRows);
    assert(s.contentWidth == 120 - navWidth - 1 - scrollGutter);
}

@("ui_gallery.state.inspectorAndSidebarShareTheWidthWithoutOverflow")
@safe unittest
{
    // The two side panels resolve against each other without circularity, and
    // in every combination the content pane keeps a positive width — the
    // overflow this rules out: pin + panel on a narrow surface pushing the
    // body row past the right edge.
    GalleryState s;
    s.inspectorOpen = true;

    // Wide: both show.
    s.surface = Size(120, 40);
    assert(s.navVisible && s.inspectorVisible);
    assert(s.contentWidth == 120 - (navWidth + 1) - (inspectorWidth + 1)
        - scrollGutter);

    // The conventional terminal: the panel shows and the sidebar yields to it.
    s.surface = Size(80, 24);
    assert(s.inspectorVisible && !s.navVisible);
    assert(s.contentWidth == 80 - (inspectorWidth + 1) - scrollGutter);

    // A pinned sidebar outranks the panel.
    s.navPinned = true;
    assert(s.navVisible && !s.inspectorVisible);
    s.navPinned = false;

    // Below the threshold the panel yields entirely; toggled "open" is kept,
    // so widening the surface brings it back without another keypress.
    s.surface = Size(50, 24);
    assert(!s.inspectorVisible && s.inspectorOpen);
}

@("ui_gallery.state.terms.idsAreMonotonicAndNeverReused")
@safe pure nothrow @nogc unittest
{
    // Closing a tab must not renumber the rest — a tab's hit ids are issued
    // under its id, and a press resolved against last frame's tree must land
    // on the same tab this frame.
    TermsState t;
    assert(t.spawn() == 1 && t.spawn() == 2 && t.spawn() == 3);
    assert(t.count == 3 && t.active == 2);

    t.close(0);
    assert(t.count == 2);
    assert(t.tabs[0].id == 2 && t.tabs[1].id == 3, "surviving ids unchanged");

    // A fresh spawn continues the sequence — id 1 is spent forever.
    assert(t.spawn() == 4);
}

@("ui_gallery.state.terms.activeFollowsItsTabAcrossCloses")
@safe pure nothrow @nogc unittest
{
    TermsState t;
    cast(void) t.spawn();
    cast(void) t.spawn();
    cast(void) t.spawn();

    // Closing before the active slot shifts it left with its tab…
    t.active = 1;
    t.close(0);
    assert(t.active == 0 && t.tabs[t.active].id == 2);

    // …and closing the last tab clamps rather than dangles.
    t.active = 1;
    t.close(1);
    assert(t.active == 0 && t.count == 1);

    // The last close drops keyboard capture with the tab it was aimed at.
    t.focused = true;
    t.close(0);
    assert(t.count == 0 && !t.focused);
}

@("ui_gallery.state.terms.spawnFillsAndStopsAtTheCap")
@safe pure nothrow @nogc unittest
{
    TermsState t;
    foreach (i; 0 .. maxTerms)
        assert(t.spawn() != 0);
    assert(t.full);
    assert(t.spawn() == 0, "a full strip refuses, not overwrites");
    assert(t.tabs[0].labelText == "shell 1");
    assert(t.tabs[maxTerms - 1].labelText[0 .. 6] == "shell ");
}

@("ui_gallery.state.terms.cycleWraps")
@safe pure nothrow @nogc unittest
{
    TermsState t;
    cast(void) t.spawn();
    cast(void) t.spawn();
    cast(void) t.spawn();
    t.active = 2;
    t.cycle(1);
    assert(t.active == 0, "forward wraps");
    t.cycle(-1);
    assert(t.active == 2, "backward wraps");
    t.close(1);
    t.close(1);
    t.cycle(1);
    assert(t.active == 0, "a single tab does not move");
}

/// The Primitives page's specimen image, in pixels (`IMG2` needs an extent;
/// the registry needs bytes). Small on purpose — it is a swatch, not a photo,
/// and the toolkit decodes nothing, so a generated one keeps the catalog free
/// of an asset pipeline it is not demonstrating.
enum Size swatchSize = Size(64, 32);

/// `swatchSize` worth of RGBA: a two-axis gradient under a checkerboard, so
/// the aspect ratio and the fit are both readable at a glance.
ubyte[] swatchPixels(in Size size) @safe pure nothrow
{
    auto px = new ubyte[](cast(size_t) size.width * size.height * 4);
    foreach (y; 0 .. size.height)
        foreach (x; 0 .. size.width)
        {
            const i = (cast(size_t) y * size.width + x) * 4;
            const dark = ((x / 8) + (y / 8)) % 2 == 0;
            px[i + 0] = cast(ubyte)(x * 255 / (size.width - 1));
            px[i + 1] = cast(ubyte)(y * 255 / (size.height - 1));
            px[i + 2] = dark ? 0x30 : 0xc0;
            px[i + 3] = 0xFF;
        }
    return px;
}

@("ui_gallery.state.swatchIsFullyCoveredRgba")
@safe pure nothrow unittest
{
    // The upload path rejects a buffer shorter than width*height*4 rather
    // than reading uninitialised memory, so the generator must not produce
    // one.
    const px = swatchPixels(swatchSize);
    assert(px.length == cast(size_t) swatchSize.width * swatchSize.height * 4);
    assert(px[3] == 0xFF && px[$ - 1] == 0xFF, "opaque throughout");
}

@("ui_gallery.state.aFileThemeIsShownUntilABuiltInIsChosen")
@system unittest
{
    import sparkles.ui.theme_file : exportTheme, loadThemeDocument;
    import sparkles.ui.themes : builtinThemes;

    // `--theme <file>`: the loaded theme is what every slot resolves against
    // while the flag is set, and the catalog's own list once it is cleared.
    auto loaded = loadThemeDocument(exportTheme(builtinThemes["nord"]));
    assert(loaded.hasValue);
    auto owned = new Theme;
    *owned = loaded.value.theme;
    owned.name = "my-theme";
    fileTheme = cast(immutable(Theme)*) owned;
    scope (exit) fileTheme = null;

    auto s = GalleryState(useFileTheme: true);
    assert(s.themeName == "my-theme");
    assert(s.theme.defaultBg == builtinThemes["nord"].defaultBg);
    s.useFileTheme = false;
    assert(s.themeName == themeNames[s.themeIndex]);
}
