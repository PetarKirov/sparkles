/**
The gallery itself: the component `runApp` drives.

$(B `view` and `handle` are member templates over the host type.) One source
serves the recording host, the terminal host and the GPU host — the gallery
names no canvas, no window and no terminal, which is the property the catalog
exists to demonstrate rather than assert.

The shell is a header band, a page list, the page, and a status bar. Everything
interactive in it is a toolkit state machine advanced by transformation, so a
scripted event list run through the recording host reproduces exactly what a
person pressing the same keys would get.
*/
module gallery;

import core.time : Duration, msecs;
import std.conv : text;

import sparkles.base.term_control : PointerShape;
import sparkles.input : ColorSchemeEvent, CompositionEvent, Event, FocusEvent, isDismiss, Key, KeyAction,
    KeyEvent, match, PasteEvent,
    PointerAction, PointerButton, PointerEvent, ResizeEvent, WheelEvent;
import sparkles.terminal_view.cell_paint : paintCells;
import sparkles.ui.components.dock : Axis, DockContainer, PaneId, RouteKind;
import sparkles.ui.components.chrome : headerBar, scrollView;
import sparkles.ui.components.scroll_body : scrollSeconds;
import sparkles.ui.pointer_affordance : Affordance, shapeOf;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.ui.geometry : Constraints, Insets, Point, Rect, SizeSpec;
import sparkles.ui.layout : CellMeasure, Frame, layout;
import sparkles.ui.state : hoverTargets, keyedRects, ScrollState,
    wantedPointerShape;
import sparkles.ui.style : BorderStyle, Decoration, Slot, TextStyle, Visual;
import sparkles.ui.widget : Align, Builder, Widget, WidgetKind, WidgetTree;

import sparkles.ui.components.tree_view : TreeStep;
import sparkles.ui.editor.field : FieldSetup;
import sparkles.ui_app.backend : Backend;
import sparkles.ui_app.run_app : AppTheme;
import inspector : inspectorActivate, inspectorBody, inspectorInnerWidth;
import keymap : acceptsTyped, bindingsAt, Binding, Chord, commandFor,
    galleryBindings, GalleryCommand, GalleryContext, GalleryScope,
    normaliseGrabKey, ShiftReq, terminalGrabPolicy;
import sparkles.ui.components.lantern_view : BoxLayout, LabelArena, LanternStyle,
    Placement, viewLantern;
import sparkles.ui.lantern : ltnStep = step, StepKind;
import kit;
import pages.text_page : noteWidth;
import pages.split_page : dividerKey, splitMax = maxPane, splitMin = minPane;
import pages.terminal_page : paneHeight, tabKey, termActionsKey, termBarKey, termPaneKey,
    terminalOwns = ownsId;
import pages.components_page : actionsKey, chromeBarKey, equalTabsKey, samplesKey, tabsKey;
import pages.dock_page : dockAreaKey;
import pages.machines_page : tilesKey;
import pages.overlays_page : buttonKey, menuKey;
import pages.property_page : rowsKey;
import pages.scrolling_page : demoBarKey;
import pages.text_page : noteKey;
import pages.themes_page : themeRowsKey;
import pages.tree_page : allOpenRowsKey, treeRowsKey;
import inspector : inspectorTreeKey;
import sparkles.ui.hit_ids : HitKey;
import pages.overlays_page : closeOverlayMenu = closeMenu, cancelOverlayPress = cancelPress,
    overlayMenuPainted = painted;
import registry : claimPageHits, overlaysPageIndex, pages, propertyPageIndex, stepPage,
    dockPageIndex, terminalPageIndex;
import sparkles.ui.overlay : DismissReason;
import scrollbars;
import sparkles.base.term_color : RgbColor;
import sparkles.ui.effect : applyThemeEffects, Builtin, EffectBinding,
    EffectParam, EffectRegistry, ThemeEffects;
import sparkles.ui.image : ImageRegistry;
import state;
import sparkles.terminal_view.component : hasPixelCanvas, reportsCellPixels, TerminalViewOptions;

// The native host keeps what the Terminal page paints a pane through: a
// drift fails this build, not the page at run time (`UVX11`).
version (UiAppGuiVulkan)
{
    import sparkles.ui_app.native_loop : NativeHost;

    static assert(hasPixelCanvas!NativeHost && reportsCellPixels!NativeHost,
        "the native host no longer offers what a terminal pane paints through");
}
import sparkles.terminal_view.input : ExitBehavior;
import sparkles.terminal_view.pool : TerminalPool;

// No module-level `@safe:` here, deliberately. `view` and `handle` are member
// templates instantiated against every host, and the GPU host's `size` and
// `frameSeconds` are `@system` — forcing `@safe` on the templates would reject
// the very backend the gallery exists to run on. The attributes infer, exactly
// as they do for `isCanvas` and `isHost`; the pure view helpers below, being
// non-templates, are annotated by hand.
//
// The theme accessor is `@safe` because `runApp` probes for it from a context
// that may be either.

// The capture-release chords and the scrollback pass-through are the grab
// policy's data (`terminalGrabPolicy` in `keymap`), routed through
// `sparkles.ui.focus.checkGrab` — not a hand-written predicate here.

/**
How often a pane the ring is $(B not) driving is polled for output (`UGL-O9`).

The interval a shell's output can lag by when the sync `pump()` carries it —
20 Hz, which reads as immediate and is what the startup-fixed
`RunConfig.idleTimeoutMs` used to cost $(B every) page. Asked per frame now
(`HST16`), and only while such a pane exists, so it is the Terminal page's
bill rather than the catalog's.
*/
enum Duration ptyPollInterval = 50.msecs;

/**
What each element of the gallery is under the pointer (`INP29`): its one
table, by the hit key that names the element. Rows, tabs, buttons, tiles and
menu items activate; the note and the terminal pane are text; every bar
scrolls; the Split divider moves across. Anything else — a page's blank
space, an inert label — is inert, and wants `default`.
*/
Affordance affordanceOf(in GalleryState s, size_t hit) @safe pure nothrow @nogc
{
    static immutable HitKey[] activates = [navKey, inspectorTreeKey, themeRowsKey,
        tabsKey, equalTabsKey, actionsKey, treeRowsKey, allOpenRowsKey, rowsKey,
        tilesKey, menuKey, buttonKey, termActionsKey];
    static immutable HitKey[] texts = [noteKey, termPaneKey];
    static immutable HitKey[] bars = [contentBarKey, inspectorBarKey, demoBarKey,
        samplesKey, chromeBarKey, termBarKey];

    HitKey key;
    size_t index;
    if (hit == 0 || !s.hits.ownerOf(hit, key, index))
        return Affordance.inert;
    foreach (k; activates)
        if (key == k)
            return Affordance.activate;
    // A terminal tab and its close box: one key per tab, by its id.
    if (key.tag == tabKey(0).tag)
        return Affordance.activate;
    foreach (k; texts)
        if (key == k)
            return Affordance.text;
    foreach (k; bars)
        if (key == k)
            return Affordance.scrollY;
    if (key == dividerKey)
        return Affordance.divideX;
    return Affordance.inert;
}

/// A chord's display label, for the status bar and the help overlay. GC
/// strings are fine — the gallery is not a `@nogc` surface, and the label
/// feeds a per-frame widget text.
private string chordText(in Chord c) @safe pure
{
    import std.conv : to;

    string s;
    if (c.ctrl)
        s ~= "ctrl+";
    if (c.alt)
        s ~= "alt+";
    if (c.key == Key.char_)
    {
        dchar shown(dchar ch)
            => c.shift == ShiftReq.yes && ch >= 'a' && ch <= 'z'
                ? cast(dchar)(ch + ('A' - 'a')) : ch;
        if (c.shift == ShiftReq.yes && !(c.ch >= 'a' && c.ch <= 'z'))
            s ~= "shift+";
        s ~= c.ch == ' ' ? "Space" : shown(c.ch).to!string;
        if (c.chEnd)
            s ~= "-" ~ shown(c.chEnd).to!string;
    }
    else
    {
        if (c.shift == ShiftReq.yes)
            s ~= "shift+";
        s ~= namedKey(c.key);
    }
    return s;
}

/// ditto
private string namedKey(Key k) @safe pure nothrow @nogc
{
    switch (k)
    {
        case Key.up: return "↑";
        case Key.down: return "↓";
        case Key.left: return "←";
        case Key.right: return "→";
        case Key.enter: return "⏎";
        case Key.tab: return "Tab";
        case Key.escape: return "Esc";
        case Key.back: return "Back";
        case Key.home: return "Home";
        case Key.end: return "End";
        case Key.pageUp: return "PgUp";
        case Key.pageDown: return "PgDn";
        case Key.backspace: return "⌫";
        default: return "?";
    }
}

/// ditto
struct Gallery
{
    /// Everything the gallery knows.
    GalleryState s;

    /// The Terminal page's live instances — non-copyable, pointer-pinned, so
    /// they cannot live inside the state value. Keyed by tab id.
    /// The tabs' instances, keyed by the tab's minted id.
    TerminalPool!maxTerms store;

    /// Reap children and release pane textures before the host closes its window.
    void shutdown(H)(ref H h) @trusted
    {
        store.closeAll();
    }

    /// Set by `main` for a real run. The recorded tests and `--render` leave
    /// it off, so a scripted `n` raises the request flag without forking a
    /// shell into the test harness.
    bool spawnEnabled;

    /**
    The body band's tiling as a dock (`DCK1`): three panes in one horizontal
    split, so the two seams between them are $(B draggable dividers) rather
    than fixed chrome. The container owns the extents and the drag machine;
    the widget row keeps painting exactly what it painted — the divider IS
    the gap column the row already had — and the shell mirrors the arranged
    widths into `s.navCols`/`s.inspCols` for the pure views.
    */
    DockContainer dock;

    /// The Primitives page's specimen image and the bytes it was decoded
    /// from (`IMG3`: the registry lives beside the tree, never inside it).
    /// Registered on the first frame, because that is when a host exists.
    private ImageRegistry images;
    private ubyte[] imagePixels;

    /// The key guide's label storage (`LTN5`): the panel's widgets borrow
    /// their text from it, so it lives as long as the frame they paint in.
    private LabelArena guideLabels;

    /// The effect registry (`EFX13`) and its built-in ids, registered on the
    /// first frame beside the image one and bound to the host the same way.
    EffectRegistry fx;
    private EffectParam[] fxParams;
    private EffectParam[] bloomParams; /// ditto, for `Builtin.bloom`

    private enum PaneId paneNav = 1;
    private enum PaneId paneContent = 2;
    private enum PaneId paneInsp = 3;

    private bool prevTermFocus;
    private bool termDragActive; // a left drag started in the terminal pane; it owns drag/release until release
    private uint termDragPaneId; // the pane that drag started in — its release goes there, not to the active tab
    private int dbgFrame; // the UIG_SHOT self-verification hook's clock

    /**
    The theme this frame paints in.

    Declaring it is what turns the Themes page from a list of names into a
    browser: `runApp` probes for this member and, finding it, resolves every
    slot on every page against whatever the gallery currently has selected.
    */
    AppTheme theme() const @safe
    {
        const t = s.theme;
        return AppTheme(
            palette: t.effectivePalette,
            pageFg: rgbOr(t.defaultFg, 0xcc, 0xcc, 0xcc),
            pageBg: rgbOr(t.defaultBg, 0x00, 0x00, 0x00),
            lineHeights: t.fonts.lineHeights,
        );
    }

    /// One frame.
    WidgetTree view(H)(ref H h)
    {
        noteHost(h);
        applyProfile(h);

        // The dock arranges the body band before anything reads a width:
        // `contentWidth` is a mirror of what the container tiled, and the
        // page view is about to consume it.
        syncDock();

        // A window paces frames; a terminal wakes on input and reports zero.
        // The toast's own mode follows from that (see `toastConfigFor`).
        static if (__traits(compiles, { float f = h.frameSeconds; }))
            const dtMs = cast(int)(h.frameSeconds * 1000);
        else
            const dtMs = 0;
        s.hasFrameClock = dtMs > 0;
        if (s.toast.visible && s.hasFrameClock)
            s.toast = s.toast.stepped(dtMs, toastConfigFor(true));

        // The shell owns the clock, so a page cannot read one: it is handed the
        // delta and says whether it wants another frame.
        const pageAnimating = stepPage(s, dtMs);

        // The Terminal page's side effects — spawn/close requests, the
        // per-tab pty pump, title and exit mirroring — before the page view
        // reads the state they update. A pure page cannot do any of this.
        syncTerminals(h);

        // `UIG_SHOT=<file>`: the GPU arm's self-verification hook — let the
        // page settle, screenshot, quit. How a page's pixels get checked
        // from a test script, no human and no display assumptions in the
        // way (the terminal-view component has the same idea in
        // `debugScreenshotAndExit`). On the Terminal page it also spawns
        // three shells, runs a command and scrolls back, so the capture
        // shows the tabs and scrollback. Only there: every other page's
        // capture used to fork three shells it never showed, which made a
        // demo of an image or an effect depend on the pty layer.
        // Any arm that can capture a frame: the raylib window or the native
        // one. The native arm draws only when asked to, so the hook asks for
        // every frame it counts.
        static if (__traits(hasMember, H, "screenshot"))
        {
            import std.process : environment;

            const shot = environment.get("UIG_SHOT");
            if (shot !is null)
            {
                h.requestFrame();
                dbgFrame++;
                // Freeze every effect's animation at one phase, so two
                // captures of the same page are byte-comparable (`DBG1`).
                static if (__traits(hasMember, H, "pinEffectClock"))
                    if (dbgFrame == 1)
                        h.pinEffectClock(1.0f);
                const onTerminal = pages[s.page].title == "Terminal";
                if (onTerminal && (dbgFrame == 30 || dbgFrame == 40 || dbgFrame == 50))
                    s.terms.spawnRequested = true;
                if (onTerminal && dbgFrame == 80 && s.terms.any)
                    if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
                        () @trusted {
                            import sparkles.terminal_view.input : pty_write;

                            static immutable cmd = "seq 1 100\r";
                            pty_write(tv.s.pty_fd, cmd.ptr, cmd.length);
                        }();
                if (onTerminal && dbgFrame == 200)
                    scrollTerminal(-30);
                // Through the host: the capture must land between the last draw
                // call and the swap, which only the arm knows. raylib's
                // `TakeScreenshot` called from here wrote a black PNG on macOS.
                static if (__traits(hasMember, H, "screenshot"))
                    if (dbgFrame == 260)
                        h.screenshot(shot);
                if (dbgFrame == 280)
                    h.quit();
            }
        }

        // The frame's hit ids (`INP27`): begin the registry's frame, then ask
        // for every block this frame stamps — the shell's, the showing page's
        // (the inspector claims its rows as it builds) — after the side
        // effects above have settled the tabs and the page, and before any
        // view reads a block.
        s.hits.beginFrame();
        s.hits.block(navKey, pages.length);
        s.hits.block(contentBarKey);
        if (s.inspectorVisible)
            s.hits.block(inspectorBarKey);
        claimPageHits(s);

        auto b = Builder();

        // The page first, so its natural height is known before the scroll
        // view that clips it is built — one measurement, shared by the
        // viewport, the clamp and the scrollbar, so the three cannot disagree.
        // In the measures the frame is laid out in, prose in its faces too.
        auto tm = measureOf(h);
        syncNote(tm);
        const pageRoot = pages[s.page].view(b, s);
        s.contentRows = measureHeight(b, pageRoot, s.contentWidth, tm);
        const viewport = s.contentHeight;
        dock.contentExtent(paneContent, s.contentWidth, s.contentRows);

        const header = shellHeader(b);

        // The inspector panel, the same shape one band over: build the body,
        // measure it, clamp the machine against the measurement, ease. Built
        // AFTER the page so its dump describes this frame's subject at this
        // frame's width.
        uint inspRoot;
        if (s.inspectorVisible)
        {
            inspRoot = inspectorBody(b, s);
            s.inspectorRows = measureHeight(b, inspRoot,
                inspectorInnerWidth(s), tm);
            dock.contentExtent(paneInsp, inspectorInnerWidth(s),
                s.inspectorRows);
        }
        dock.tickScroll(dtMs / 1000.0f, s.caps);
        const content = contentPane(b, pageRoot, viewport);
        // The bands are pinned to one row each rather than left to fit. On a
        // short terminal the sidebar's natural height exceeds the surface, and
        // a column that has to reclaim the difference takes it from whichever
        // child will give — which was the header, leaving it drawn on top of
        // the page. `grow` on the body is what absorbs the shortfall.
        b.nodes[header].height = SizeSpec.fixed(1);

        // On a narrow surface the list yields its width rather than squeezing
        // the catalog into a third of the screen. `collapsed`, not `hidden`:
        // hidden would keep the 22 cells and give the page nothing.
        uint[] bodyChildren;
        if (s.navVisible)
            bodyChildren ~= navPane(b);
        bodyChildren ~= content;
        if (s.inspectorVisible)
            bodyChildren ~= inspectorPane(b, inspRoot, viewport);

        const body_ = b.add(Widget(
            kind: WidgetKind.row,
            children: bodyChildren,
            gap: s.navVisible || s.inspectorVisible ? 1 : 0,
            height: SizeSpec.grow(),
        ));
        const footer = statusBar(b);
        b.nodes[footer].height = SizeSpec.fixed(1);

        uint root = b.add(Widget(
            kind: WidgetKind.column,
            children: [header, body_, footer],
            width: SizeSpec.grow(),
            height: SizeSpec.grow(),
        ));

        if (s.lantern.shown)
            root = b.add(Widget(
                kind: WidgetKind.stack,
                children: [root, guideOverlay(b, h.size.width)],
                width: SizeSpec.grow(),
                height: SizeSpec.grow(),
            ));

        // An animation asks for one more frame at a time, so a finished one
        // stops costing anything without having to remember to turn itself off.
        // …including the scrollbar's width, which is why hovering one is an
        // animation rather than a jump: the frames it asks for are the frames
        // the ease needs.
        if ((s.toast.visible || pageAnimating
                || dock.panesMoving
                || easing(dock.scrollOf(paneContent), s.caps)
                || easing(dock.scrollOf(paneNav), s.caps)
                || easing(s.demoView, s.caps)
                || easing(s.chromeView, s.caps)
                || easing(s.termView, s.caps)
                || easing(dock.scrollOf(paneInsp), s.caps)) && s.hasFrameClock)
            h.requestFrame();

        return b.finish(root);
    }

    /// Narrows the host to the live profile (`CAP5`), or widens it back to its
    /// own declaration for `native`. A host without the errand paints what it
    /// declares, and the switch still records the choice.
    private void applyProfile(H)(ref H h)
    {
        static if (__traits(hasMember, H, "narrowTarget"))
        {
            if (s.profile == ProfileChoice.native && s.emulator == EmulatorChoice.none)
                h.widenTarget();
            else
                h.narrowTarget(narrowingOf(s.profile, s.emulator));
        }
    }

    /// Remembers the host's coordinate mapping without advancing a frame.
    private void noteHost(H)(ref H h)
    {
        // `KBD3`: Ctrl-C is the host's interrupt — except while a shell owns
        // the keyboard, which must receive it as the shell's own.
        static if (__traits(hasMember, H, "grabKeyboard"))
            h.grabKeyboard(terminalCaptures);
        // `IMG3`: register once, then hand the registry to whichever host we
        // got. A terminal or recording host accepts it and draws `IMG4`'s
        // placeholder; a window resolves the handle and draws pixels. The
        // page below does not branch on which.
        if (!s.sampleImage.valid)
        {
            imagePixels = swatchPixels(swatchSize);
            s.sampleImage = images.register(imagePixels, swatchSize,
                "a colour swatch");
        }
        if (fxParams is null)
        {
            // The built-ins are already in `fx` — every registry starts with
            // them (`EFX15`) — so this only tunes and, on request, rebinds.
            // `EFX16`, as a runnable demonstration: `UIG_EFFECTS=off` makes
            // the THEME rebind the built-ins to nothing. Nothing in any page
            // changes — the widgets still name the same ids — and every
            // specimen paints unaffected. Run the Effects page with and
            // without it and diff.
            //
            // An environment variable rather than a key because this is a
            // harness hook, like `UIG_SHOT`: it exists to be scripted.
            import std.process : environment;

            // `EFX21`'s parameter channel, in use: the built-in's own
            // default is the CRT's 0.18, which is right for a whole screen
            // and nearly invisible on a four-row panel. A catalogue specimen
            // wants to be legible, so the shell says so — without touching
            // the registered effect, and without the page knowing.
            fxParams = [EffectParam("uAmount", [0.55f, 0, 0, 0], 1)];
            fx.setParams(Builtin.curvature, fxParams);
            // Likewise bloom: the CRT's threshold keeps the glow to what is
            // nearly white, which on a catalogue panel is almost nothing.
            // Lower and stronger, so the specimen reads as a glow. (The radius is
            // a tap SPACING: past ~2 texels the nine taps leave gaps, and the
            // glow turns into a dotted halftone.)
            bloomParams = [
                EffectParam("uBloomThreshold", [0.3f, 0, 0, 0], 1),
                EffectParam("uBloomRadius", [1.5f, 0, 0, 0], 1),
                EffectParam("uBloomIntensity", [1.6f, 0, 0, 0], 1),
            ];
            fx.setParams(Builtin.bloom, bloomParams);

            if (environment.get("UIG_EFFECTS") == "off")
            {
                ThemeEffects off;
                off.scanlines = EffectBinding(bound: true, enabled: false);
                off.phosphor = EffectBinding(bound: true, enabled: false);
                off.dim = EffectBinding(bound: true, enabled: false);
                off.spectrum = EffectBinding(bound: true, enabled: false);
                applyThemeEffects(fx, off);
            }
        }
        // The host borrows the registry for the frame it is about to paint.
        // `@trusted`: the host is created inside the run this component was
        // handed to, so its lifetime is contained in this object's — the
        // pointer cannot outlive the field it names.
        auto imagesP = (() @trusted => &images)();
        static if (__traits(compiles, h.images(imagesP)))
            h.images(imagesP);

        // The terminal arm is the one that HONOURS tier-0 (`EFX9`), which is
        // the inversion the tier model predicts and the Effects page explains.
        auto fxP = (() @trusted => &fx)();
        const fxFg = rgbOr(s.theme.defaultFg, 0xcc, 0xcc, 0xcc);
        // Probe the EXACT expression that is about to run. Probing a
        // stand-in (`h.effects(fxP, RgbColor.init)`) hid a plain missing
        // import for a whole build: the trait was false because `RgbColor`
        // was not in scope HERE, nothing failed to compile, and every effect
        // silently degraded on the GPU arm.
        static if (__traits(compiles, h.effects(fxP, fxFg)))
            h.effects(fxP, fxFg);

        s.surface = h.size;
        s.backend = h.backend;
        s.caps = h.capabilities;
        // `SCV14`: what every scroll does follows from the target the host
        // paints for, the profile switch's narrowing included — a window
        // glides by the pixel, a terminal steps whole rows at once.
        static if (__traits(compiles, { TargetCapabilities t = h.target; }))
            adoptScrollTarget(h.target);
        s.guiCellW = 0;
        s.guiCellH = 0;
        static if (__traits(compiles, h.cellWidth, h.cellHeight))
        {
            if (s.backend == Backend.gui)
            {
                s.guiCellW = h.cellWidth;
                s.guiCellH = h.cellHeight;
            }
        }
        else static if (__traits(compiles, {
                int cw_ = h.canvas.cellW;
                int ch_ = h.canvas.cellH;
            }))
            if (s.backend == Backend.gui)
            {
                s.guiCellW = h.canvas.cellW;
                s.guiCellH = h.canvas.cellH;
            }
        dock.cellW = s.guiCellW > 0 ? s.guiCellW : 1;
        dock.cellH = s.guiCellH > 0 ? s.guiCellH : 1;
    }

    /// Every scroller the shell and its pages own takes the target (`SCV14`).
    private void adoptScrollTarget(in TargetCapabilities target) @safe
    {
        dock.adopt(target, s.caps);
        s.demoView.adopt(target, s.caps);
        s.chromeView.adopt(target, s.caps);
        foreach (ref bar; s.componentBars)
            bar.adopt(target, s.caps);
        s.prop.tv.adopt(target, s.caps);
    }

    /// One event.
    void handle(H)(ref H h, in Event e)
    {
        e.match!(
            (in KeyEvent k) { onKey(h, k); },
            (in PointerEvent p) { onPointer(h, p); },
            (in WheelEvent w) { onWheel(h, w); },
            (in ResizeEvent r) { s.surface = r.size; },
            (in PasteEvent p) { onPaste(p); },
            (in ColorSchemeEvent c) { onColorScheme(c); },
            (in CompositionEvent c) { onComposition(h, c); },
            (in FocusEvent f) { onWindowFocus(f); },
            (in _) {},
        );
    }

    /// The window losing focus cancels a press in progress, as the input
    /// adapter releases its buttons, and offers the open menu that cause
    /// to close (`DSM`).
    private void onWindowFocus(in FocusEvent f) @safe
    {
        if (f.focused)
            return;
        cancelOverlayPress(s); // its release must not reopen the menu, nor be spent
        // The shell's dock lets go of its press too: that release goes to
        // another window, and a pane it kept would own the next drag.
        const route = dock.handle(Event(PointerEvent(action: PointerAction.release,
            button: PointerButton.left, pos: Point(-1, -1))));
        if (route.relayout)
            reflexCentre();
        // Only a menu on screen is dismissed: one on a page not shown, not
        // yet painted since its page came back, or scrolled away, waits.
        if (s.overlayMenuOpen && s.overlayMenuShown && !s.overlayMenuFresh)
            cast(void) closeOverlayMenu(s, DismissReason.windowDeactivated);
    }

    /// A paste belongs where the keys go: into the focused shell, which the
    /// pane hands to the program in it as a paste (`INP21`), or into the
    /// Property page's filter while it is typed into, whole (`EDI4`) — the
    /// answer to the filter's own clipboard read among them (`EDY5`).
    /// Anywhere else it is dropped.
    private void onPaste(in PasteEvent p) @safe
    {
        if (terminalCaptures)
        {
            if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
                (() @trusted => tv.onPaste(p))();
            return;
        }
        if (!noteTakesKeys && (s.page != propertyPageIndex || !s.prop.built || !s.prop.tv.searching))
        {
            pasteBuf = null;
            return;
        }
        pasteBuf ~= p.text[];
        if (!p.last)
            return;
        if (noteTakesKeys)
        {
            cast(void) s.textDemo.note.paste(pasteBuf, p.request);
            pasteBuf = null;
            return;
        }
        if (s.prop.tv.filterPaste(pasteBuf, p.request) == TreeStep.rebuild)
            s.prop.refresh();
        pasteBuf = null;
    }

    /// An input method's composition goes where typed text goes (`EDI2`):
    /// the Property page's filter while it is typed into, else nowhere.
    private void onComposition(H)(ref H h, in CompositionEvent update)
    {
        import sparkles.ui_app.host : withPreedit;

        if (noteTakesKeys)
            return withPreedit(h, update, (scope const(char)[] preedit) {
                cast(void) s.textDemo.note.compose(update, preedit);
            });
        if (s.page != propertyPageIndex || !s.prop.built || !s.prop.tv.searching)
            return;
        withPreedit(h, update, (scope const(char)[] preedit) {
            cast(void) s.prop.tv.filterCompose(update, preedit);
        });
    }

    /// A paste's chunks so far, for the Property page's filter.
    private char[] pasteBuf;

    /// How `h`'s fields edit: its backend's key table and what it does with
    /// the clipboard (`EDK1`, `EDY5`).
    private static FieldSetup fieldSetupFor(H)(ref H h)
    {
        import sparkles.ui.editor.keys : EditorTarget, windowTarget;
        import sparkles.ui_app.host : canReadClipboard;

        FieldSetup setup;
        setup.target = h.backend == Backend.gui ? windowTarget : EditorTarget.terminal;
        setup.clipboardWrite = __traits(compiles, h.clipboard(""));
        static if (canReadClipboard!H)
            setup.clipboardRead = h.capabilities.clipboardRead;
        return setup;
    }

    /**
    The draw phase (`HST13`): the Terminal page's live pane, painted into the
    rect this same frame's layout gave its keyed box — `TVW7`'s whole point.
    Every other page paints nothing here and costs nothing.
    */
    void paint(H)(ref H h, in WidgetTree tree, in Frame[] frames)
    {
        // What this frame shows is on screen from here on (`DSM9`).
        overlayMenuPainted(s, tree, frames);
        if (s.page != terminalPageIndex || !s.terms.any)
            return;
        auto tv = store.byId(s.terms.tabs[s.terms.active].id);
        if (tv is null)
            return;
        foreach (kr; keyedRects(tree, frames))
            if (kr.key == keyTermPane)
            {
                // The pane box is borderless — the group's border wraps it
                // and the bar together — so the keyed rect IS the cell grid.
                const inner = kr.rect;
                if (inner.width <= 0 || inner.height <= 0)
                    return;
                // Next frame's grid follow reads this: layout's rect exists
                // only now, at paint time — the one-frame lag is the design.
                s.terms.paneCols = cast(ushort) inner.width;
                s.terms.paneRows = cast(ushort) inner.height;
                s.terms.paneX = cast(ushort) inner.x;
                s.terms.paneY = cast(ushort) inner.y;
                static if (__traits(compiles, { auto c_ = h.canvas; auto f_ = c_.fonts; }))
                    paintTermChrome(h, tv, inner); // padding fill + pane + rail
                else static if (hasPixelCanvas!(typeof(h)))
                    paintTermPixels(h, tv, inner);
                else static if (__traits(compiles, paintCells(tv.s, h.canvas, inner)))
                    // An lvalue canvas (the recorder). The paint is C FFI over
                    // this instance's own live handles, hence the trust.
                    (() @trusted => paintCells(tv.s, h.canvas, inner))();
                else
                {
                    // The canvas is minted per call (the terminal host); it
                    // is a view over the grid, so a copy paints the same cells.
                    auto c = h.canvas;
                    (() @trusted => paintCells(tv.s, c, inner))();
                }
                return;
            }
    }

    // ── keyboard ────────────────────────────────────────────────────────────

    private void onKey(H)(ref H h, in KeyEvent k)
    {
        // The routing chain (`FOC4`, keymap.md): grab → modal/focused scopes
        // (context gating in the one table) → dispatch. With a terminal
        // focused, the shell inside the pane owns the keyboard — `q`, `Tab`,
        // arrows, `Ctrl+C` are $(I its) keys, not the gallery's, and releases
        // forward too (the terminal-grade keyboard encodes them). The
        // release chords and the scrollback pass-through are the grab
        // policy's data, not a hand-written predicate — and the grab is
        // checked before the release-drop below for exactly that reason.
        if (terminalCaptures)
        {
            import sparkles.ui.focus : checkGrab, GrabVerdict, KeyGrab;

            auto grab = KeyGrab(keyTermPane);
            const verdict = k.action == KeyAction.release
                ? GrabVerdict.forward
                : checkGrab(grab, normaliseGrabKey(k), terminalGrabPolicy);
            final switch (verdict)
            {
            case GrabVerdict.released:
                s.terms.focused = false;
                return;
            case GrabVerdict.passthrough:
                // The emulator convention's scrollback keys — the second and
                // last thing the gallery keeps from a focused terminal.
                const page = s.terms.paneRows > 2 ? s.terms.paneRows - 1 : 1;
                return scrollTerminal(k.key == Key.pageUp ? -page : page);
            case GrabVerdict.forward:
                if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
                    cast(void) (() @trusted => tv.sendKey(k))();
                return;
            case GrabVerdict.none:
                assert(0, "an active capture always has a grab");
            }
        }

        // The Escape that closed the menu: its auto-repeat is the menu's,
        // until a release or any other key ends the hold.
        if (s.overlayEscapeHeld)
        {
            if (k.key == s.overlayEscapeKey && k.action == KeyAction.repeat)
                return;
            // Only its own key ends the hold (its release, or a fresh
            // press): a modifier pressed or let go meanwhile leaves the
            // key repeating.
            if (k.key == s.overlayEscapeKey)
                s.overlayEscapeHeld = false;
        }

        // A release is not a second press. Terminals never send one; a window
        // does, and an app that switched on the key alone would act twice.
        if (k.action == KeyAction.release)
            return;

        // On a target with no frame clock the toast holds until an event ends
        // it — which is this event, before it is acted on, so a key that
        // raises a new toast still raises one.
        if (!s.hasFrameClock && s.toast.visible)
            s.toast = s.toast.dismissed(toastConfigFor(false));

        // The Property page's live filter consumes typed text (its `/`
        // search is a line editor, not a chord): the editor's keys go to the
        // machine first, and anything it declines resolves normally below —
        // so Down still moves the cursor while a query is being typed.
        if (s.page == propertyPageIndex && s.prop.built && s.prop.tv.searching)
        {
            import pages.property_page : propertyFilterKey = handleFilterKey;
            import sparkles.ui.editor.field : forwardClipboard;

            // The backend's key table and what its host does with the
            // clipboard (`EDK1`, `EDY5`): a window's copy, cut and paste
            // chords, with the read answered later by a paste.
            s.prop.tv.filterSetup = fieldSetupFor(h);
            s.prop.tv.filterSetup.applyTo(s.prop.tv.filter);
            const used = propertyFilterKey(s, k);
            forwardClipboard(s.prop.tv.filter, h);
            if (used)
                return;
        }

        // The Text page's note, being edited, likewise.
        if (noteTakesKeys)
        {
            import sparkles.ui.editor.field : forwardClipboard;

            fieldSetupFor(h).applyTo(s.textDemo.note);
            const used = s.textDemo.note.key(k);
            forwardClipboard(s.textDemo.note, h);
            if (used.cancelled)
                s.textDemo.editing = false;
            if (used.handled || used.cancelled)
                return;
        }

        // Escape closes the key guide before it means anything else —
        // otherwise dismissing the panel would quit the gallery (`LTN9`).
        if (s.lantern.shown && !s.lantern.active && isDismiss(k))
        {
            s.lantern.reset();
            return;
        }
        // An open menu takes Escape as a close request (`DSM3`) before it can
        // mean quit; a policy that declines it spends the key all the same.
        if (s.page == overlaysPageIndex && s.overlayMenuOpen && isDismiss(k))
        {
            cast(void) closeOverlayMenu(s, DismissReason.closeRequest);
            s.overlayEscapeHeld = true;
            s.overlayEscapeKey = k.key;
            return;
        }

        // The ONE table, through the key guide (`LTN`): the showing page's
        // scope gets first refusal in the content region (which is what lets
        // a tree own the arrow keys without the page list losing them), and
        // the shell's rows sit last. The guide answers its own reveal row and
        // a prefix in flight; anything it leaves unbound falls to the page.
        const st = ltnStep(s.lantern, galleryBindings, k, keyContext());
        if (st.kind == StepKind.unbound)
        {
            cast(void) pageDeclinedFromNav(k);
            return;
        }
        if (st.kind != StepKind.execute)
            return;
        const r = st.cmd;
        if (pages[s.page].onCommand !is null
            && pages[s.page].onCommand(s, r.cmd, r.arg))
            return;
        final switch (r.cmd)
        {
            case GalleryCommand.none:
                cast(void) pageDeclinedFromNav(k);
                return;
            case GalleryCommand.quit: return h.quit();
            // A `reveal` row never reaches here — the guide consumes it and
            // opens its panel — but the switch stays `final`.
            case GalleryCommand.showHelp: return;
            case GalleryCommand.regionToggle, GalleryCommand.regionBack:
                s.region = s.region == Region.nav ? Region.content : Region.nav;
                return;
            case GalleryCommand.enterContent:
                s.region = Region.content;
                return;
            case GalleryCommand.moveDown: return moveWithin(1);
            case GalleryCommand.moveUp: return moveWithin(-1);
            case GalleryCommand.pagePrev:
                return setPage(s.page == 0 ? pages.length - 1 : s.page - 1);
            case GalleryCommand.pageNext:
                return setPage((s.page + 1) % pages.length);
            case GalleryCommand.pageJump: return setPage(r.arg - 1);
            case GalleryCommand.scrollPageUp:
                return scrollContent(-(s.contentHeight - 1));
            case GalleryCommand.scrollPageDown:
                return scrollContent(s.contentHeight - 1);
            case GalleryCommand.scrollHome: return scrollContent(-int.max / 4);
            case GalleryCommand.scrollEnd: return scrollContent(int.max / 4);
            case GalleryCommand.themeNext: return cycleTheme(1);
            case GalleryCommand.themePrev: return cycleTheme(-1);
            case GalleryCommand.profileNarrow: return stepProfile(1);
            case GalleryCommand.profileWiden: return stepProfile(-1);
            case GalleryCommand.toggleNavPin:
                s.navPinned = !s.navPinned;
                return;
            case GalleryCommand.toggleInspector:
                s.inspectorOpen = !s.inspectorOpen;
                return;

            // The pages' commands — answered by `onCommand` above, so an arm
            // reached here means the page it belongs to is not showing.
            case GalleryCommand.layoutWidthMode: case GalleryCommand.layoutAlignX:
            case GalleryCommand.layoutAlignY: case GalleryCommand.layoutGap:
            case GalleryCommand.layoutPadding: case GalleryCommand.layoutThird:
            case GalleryCommand.layoutGrow: case GalleryCommand.layoutShrink:
            case GalleryCommand.tracksPreset: case GalleryCommand.tracksGrow:
            case GalleryCommand.tracksShrink:
            case GalleryCommand.gridPreset:
            case GalleryCommand.textGrow: case GalleryCommand.textShrink:
            case GalleryCommand.textHang, GalleryCommand.textEdit:
            case GalleryCommand.compTabPrev: case GalleryCommand.compTabNext:
            case GalleryCommand.compAction: case GalleryCommand.compScrollDown:
            case GalleryCommand.compScrollUp:
            case GalleryCommand.treeDown: case GalleryCommand.treeUp:
            case GalleryCommand.treeExpand: case GalleryCommand.treeCollapse:
            case GalleryCommand.treeActivate: case GalleryCommand.treeOpenAll:
            case GalleryCommand.treeCloseAll:
            case GalleryCommand.propDown: case GalleryCommand.propUp:
            case GalleryCommand.propExpand: case GalleryCommand.propCollapse:
            case GalleryCommand.propActivate: case GalleryCommand.propInc:
            case GalleryCommand.propDec: case GalleryCommand.propPreview:
            case GalleryCommand.propUndo: case GalleryCommand.propRedo:
            case GalleryCommand.propFilter: case GalleryCommand.propMatchNext:
            case GalleryCommand.propMatchPrev: case GalleryCommand.propReveal:
            case GalleryCommand.propPolicy: case GalleryCommand.propExternal:
            case GalleryCommand.propOpenAll: case GalleryCommand.propCloseAll:
            case GalleryCommand.propReset:
            case GalleryCommand.tablePreset: case GalleryCommand.tableRowRules:
            case GalleryCommand.tableStubCol:
            case GalleryCommand.tableScrollLeft:
            case GalleryCommand.tableScrollRight:
            case GalleryCommand.tableScrollUp:
            case GalleryCommand.tableScrollDown:
            case GalleryCommand.scrollNext: case GalleryCommand.scrollPrev:
            case GalleryCommand.scrollNextPage: case GalleryCommand.scrollPrevPage:
            case GalleryCommand.scrollTop: case GalleryCommand.scrollBottom:
            case GalleryCommand.machAnchor: case GalleryCommand.machExtend:
            case GalleryCommand.machFocusNext: case GalleryCommand.machFocusPrev:
            case GalleryCommand.machFoldToggle: case GalleryCommand.machFoldPolarity:
            case GalleryCommand.machPulse:
            case GalleryCommand.splitShrink: case GalleryCommand.splitGrow:
            case GalleryCommand.dockShrink: case GalleryCommand.dockGrow:
            case GalleryCommand.dockTabPrev: case GalleryCommand.dockTabNext:
            case GalleryCommand.dockFocusNext: case GalleryCommand.dockWest:
            case GalleryCommand.dockEast: case GalleryCommand.dockNorth:
            case GalleryCommand.dockSouth: case GalleryCommand.dockReset:
            case GalleryCommand.termNew: case GalleryCommand.termClose:
            case GalleryCommand.termPrev: case GalleryCommand.termNext:
            case GalleryCommand.termKeepExited: case GalleryCommand.termFocus:
                return;
        }
    }

    /**
    The nav region's last word: a key the shell does not claim still reaches
    the showing page.

    The region decides the ORDER of refusal, not whether the page is asked at
    all — the page's scope resolves first in the content region (above), and
    here, where the shell's rows have already declined, the same key is
    re-resolved in the page's scope. Without this the status bar's promise is
    one the nav region cannot keep: it lists a page's keys unconditionally,
    so a reader who has not yet discovered `Tab` presses an advertised `f`
    and nothing happens. The shell's rows are still tried first, which is
    what keeps the list's own arrows (and `j`/`k`) on a page that binds them.
    */
    private bool pageDeclinedFromNav(in KeyEvent k) @safe
    {
        if (s.region != Region.nav || pages[s.page].onCommand is null)
            return false;
        const inPage = commandFor(k, GalleryContext(
            pageScope: pages[s.page].scope_, contentRegion: true));
        return inPage.cmd != GalleryCommand.none
            && pages[s.page].onCommand(s, inPage.cmd, inPage.arg);
    }

    /// The resolution context: the showing page's scope and the focused
    /// region.
    private GalleryContext keyContext() const @safe
        => GalleryContext(pageScope: pages[s.page].scope_,
            contentRegion: s.region == Region.content);

    /// Whether typed text goes to the Text page's note.
    private bool noteTakesKeys() const @safe
        => s.textDemo.editing && pages[s.page].scope_ == GalleryScope.pageText;

    /// Whether the keyboard belongs to the shell inside the pane.
    private bool terminalCaptures() const @safe
        => s.page == terminalPageIndex && s.terms.focused && s.terms.any;

    // ── the dock — the resizable body tiling ────────────────────────────────

    /**
    Builds the three-pane layout once, then per frame: visibility follows the
    shell's own yield rules, the ceilings follow the surface (hue's shape —
    a sidebar sized for a wide window must not keep that width when the
    window shrinks under it), and the arranged widths mirror into the state.
    */
    private void syncDock() @safe
    {
        import sparkles.ui.pixel_geometry : scrollbarMinExtentPx;

        dock.paintedScrollbarCellW = s.guiCellW;
        dock.paintedScrollbarCellH = s.guiCellH;
        dock.paintedScrollbarMinExtent = s.guiCellH > 0
            ? scrollbarMinExtentPx : 0;
        if (dock.layout.nodes.length == 0)
        {
            const n = dock.layout.addLeaf(paneNav,
                extent: navWidth, minExtent: navMinCols);
            const c = dock.layout.addLeaf(paneContent,
                minExtent: contentMinCols);
            const i = dock.layout.addLeaf(paneInsp,
                extent: inspectorWidth, minExtent: inspMinCols);
            dock.layout.nodes[n].scrollGutterV = gutterCells;
            dock.layout.nodes[c].scrollGutterV = gutterCells;
            dock.layout.nodes[i].scrollGutterV = gutterCells;
            dock.layout.root = dock.layout.addSplit(Axis.x,
                [n, c, i]);
        }

        dock.layout.setVisible(paneNav, s.navVisible);
        dock.layout.setVisible(paneInsp, s.inspectorVisible);

        // Ceilings, re-stated per frame so `arrange`'s re-clamp keeps both
        // side panes inside a shrinking window: a third for the list, half
        // for the panel — a dump wants width, a list of titles does not.
        const w = s.surface.width;
        dock.layout.nodes[dock.layout.nodeOf(paneNav)].maxExtent =
            w / 3 > navMinCols ? w / 3 : navMinCols;
        dock.layout.nodes[dock.layout.nodeOf(paneInsp)].maxExtent =
            w / 2 > inspMinCols ? w / 2 : inspMinCols;

        dock.arrange(bodyArea());
        mirrorDock();
        dock.contentExtent(paneNav, dock.paneExtent(paneNav), pages.length);
    }

    /// The rows the body band occupies — under the header, above the footer.
    /// The dock tiles the same rect the widget row is laid out into, which
    /// is the whole reason its divider rects land on the row's gap columns.
    private Rect bodyArea() const @safe
        => Rect(0, 1, s.surface.width, s.contentHeight);

    /// The arranged widths, into the state the pure views read. A hidden
    /// pane's mirror keeps its last value — it comes back at the width it
    /// was dragged to.
    private void mirrorDock() @safe
    {
        if (s.navVisible)
            s.navCols = dock.paneExtent(paneNav);
        if (s.inspectorVisible)
            s.inspCols = dock.paneExtent(paneInsp);
    }

    /**
    After a divider drag: a drag hands its $(B before) node the new extent,
    and the inspector divider's before node is the centre pane — which must
    stay flexible, or the page stops following the window the moment that
    divider is touched. The inspector already took its delta from the same
    drag, so unfixing the centre re-arranges to the identical picture.
    (A dock finding the catalog records — hue never sees it, because its
    flexible pane sits last.)
    */
    private void reflexCentre() @safe
    {
        const c = dock.layout.nodeOf(paneContent);
        if (c != uint.max && dock.layout.nodes[c].extent > 0)
        {
            dock.layout.nodes[c].extent = 0;
            dock.arrange(bodyArea());
        }
        mirrorDock();
    }

    /**
    The GPU arm's terminal chrome, in the one place that may paint pixels —
    the draw phase (`UGL-O6`'s exception):

    $(LIST
        * The group's interior — the layout's border-cell padding included —
            filled in the $(B terminal's own background), inset a couple of
            px so the hairline border stays visible. On this arm the border
            is a stroke, not a cell, so the padding would otherwise read as
            a dead page-colored frame; painted in the terminal's background
            it is window padding, as terminal emulators treat their own.
        * The pane's cells.
        * hue's rail: sub-cell width (⅓ cell idle, 1.5 under the pointer),
            eased by the same machine the cell bar quantizes — but the
            thumb and its grab both resolve on the same pixel track with the
            same 24 px minimum. Ordinary gallery hits are converted back to
            cells after scrollbar routing; the bar keeps the raw coordinate.
    )
    */
    private void paintTermChrome(H, TV)(ref H h, TV tv, in Rect pane)
    {
        import raylib : Color, DrawRectangle;
        import sparkles.ui.canvas : RuleEdge, Scrollbar;

        auto c = h.canvas;
        const cw = c.fonts.cellW();
        const ch = c.fonts.cellH();

        const bg = tv.background();
        enum strokePx = 2;
        (() @trusted => DrawRectangle(
            (pane.x - 1) * cw + strokePx,
            (pane.y - 1) * ch + strokePx,
            (pane.width + gutterCells + 2) * cw - 2 * strokePx,
            (pane.height + 2) * ch - 2 * strokePx,
            Color(bg.r, bg.g, bg.b, 255)))();

        tv.paintPane(h, pane);

        if (s.terms.sbTotal <= s.terms.sbLen || s.terms.sbLen <= 0)
            return;
        const thumbFg = mixRgb(bg, theme().pageFg, 0.55f);
        c.scrollbar(Scrollbar(
            rect: Rect(pane.x + pane.width, pane.y, gutterCells, pane.height),
            content: cast(int) s.terms.sbTotal,
            viewport: cast(int) s.terms.sbLen,
            offset: cast(int) s.termView.v.offset,
            fg: thumbFg,
            trackColor: mixRgb(bg, theme().pageFg, 0.25f),
            expandPercent: cast(ubyte) s.termView.vAnim.percent,
            edge: RuleEdge.right,
        ));
    }

    /// The native arm's terminal chrome: the same padding fill and rail as
    /// $(LREF paintTermChrome), through the canvas's pixel fills. Text stays
    /// blank until the font atlas (plan slice V3).
    private void paintTermPixels(H, TV)(ref H h, TV tv, in Rect pane)
    {
        import sparkles.shaders : v4;
        import sparkles.ui.canvas : RuleEdge, Scrollbar;

        const cw = h.cellWidth;
        const ch = h.cellHeight;
        const bg = tv.background();
        enum strokePx = 2;
        h.canvas.fillPx(
            (pane.x - 1) * cw + strokePx,
            (pane.y - 1) * ch + strokePx,
            (pane.width + gutterCells + 2) * cw - 2 * strokePx,
            (pane.height + 2) * ch - 2 * strokePx,
            v4(bg.r / 255.0f, bg.g / 255.0f, bg.b / 255.0f, 1));
        tv.paintPane(h, pane);
        if (s.terms.sbTotal <= s.terms.sbLen || s.terms.sbLen <= 0)
            return;
        const thumbFg = mixRgb(bg, theme().pageFg, 0.55f);
        h.canvas.scrollbar(Scrollbar(
            rect: Rect(pane.x + pane.width, pane.y, gutterCells, pane.height),
            content: cast(int) s.terms.sbTotal,
            viewport: cast(int) s.terms.sbLen,
            offset: cast(int) s.termView.v.offset,
            fg: thumbFg,
            trackColor: mixRgb(bg, theme().pageFg, 0.25f),
            expandPercent: cast(ubyte) s.termView.vAnim.percent,
            edge: RuleEdge.right,
        ));
    }

    // ── the Terminal page's frame glue ──────────────────────────────────────

    /**
    Everything the Terminal page's pure view cannot do, once per frame:
    consume the spawn/close requests, pump $(B every) live pty (a background
    child otherwise blocks on a full buffer), mirror titles and exits into
    the tab model, apply the exit policy, follow the pane rect, and report
    focus edges (DECSET 1004).
    */
    private void syncTerminals(H)(ref H h)
    {
        if (s.terms.spawnRequested)
        {
            s.terms.spawnRequested = false;
            if (spawnEnabled && !s.terms.full)
                spawnOne(h);
        }
        if (s.terms.closeRequested >= 0)
        {
            const idx = s.terms.closeRequested;
            s.terms.closeRequested = -1;
            if (idx < s.terms.count)
            {
                (() @trusted => store.closeFor(s.terms.tabs[idx].id))();
                s.terms.close(idx);
            }
        }

        // How many live panes the sync path still owes a wake (`UGL-O9`): a
        // ring-pumped tab wakes the loop itself, one on `pump()` only catches
        // up when something else does. Counted over the same walk that pumps.
        size_t polledPanes;

        for (size_t i = 0; i < s.terms.count;)
        {
            auto tv = store.byId(s.terms.tabs[i].id);
            if (tv is null)
            {
                i++;
                continue;
            }
            if (!tv.ringPumped && !s.terms.tabs[i].exited)
                ++polledPanes;
            () @trusted {
                tv.pump();
                tv.wakeForSynchronizedOutput(h);
                tv.wakeOnOutput(h);
                if (tv.takeTitleChanged())
                    s.terms.tabs[i].setLabel(tv.title);
            }();
            if (tv.s.childExited && tv.s.childReaped && !s.terms.tabs[i].exited)
            {
                s.terms.tabs[i].exited = true;
                s.terms.tabs[i].exitStatus = tv.s.childStatus;
                if (i == s.terms.active)
                    s.terms.focused = false; // a dead shell types nowhere
                // VSCode-shaped unless held: a clean exit closes its own tab,
                // a failure stays with the code in the label.
                if (!s.terms.keepExited && tv.s.childStatus == 0)
                {
                    (() @trusted => store.closeFor(s.terms.tabs[i].id))();
                    s.terms.close(i);
                    continue;
                }
            }
            i++;
        }

        // The active pane: the rect the draw phase measured last frame drives
        // the grid, and `decideRedraw` SNAPSHOTS the render state — the
        // painters iterate that snapshot, so a frame that skips it paints an
        // empty screen (a black pane with a parked cursor, as found live).
        // The gallery repaints every frame, so the returned answer is unused;
        // the snapshot is the point.
        if (s.terms.any)
            if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
                () @trusted {
                    if (s.terms.paneCols > 0 && s.terms.paneRows > 0)
                        tv.resize(s.terms.paneCols, s.terms.paneRows);
                    if (s.backend == Backend.gui)
                    {
                        static if (__traits(compiles, { float f = h.frameSeconds; }))
                            const dt = h.frameSeconds;
                        else
                            const dt = 0.0f;
                        if (tv.servicePointer(dt))
                            static if (__traits(compiles, h.requestFrame()))
                                h.requestFrame();
                    }
                    // The scrollback bar drives a ScrollView machine, but
                    // ghostty owns the real offset — apply the machine's
                    // intent as a viewport delta, then mirror the truth back
                    // into the machine and the page's numbers. Intent is
                    // measured against LAST frame's mirror, so a move ghostty
                    // made itself (a wheel just drained above, new output
                    // re-pinning the bottom) never reads as a drag. Applied
                    // BEFORE the render-state snapshot below, so the jump
                    // paints this frame.
                    if (s.termView.v.offset != s.terms.sbOffset)
                        tv.scrollViewport(cast(int)
                            (s.termView.v.offset - s.terms.sbOffset));
                    cast(void) tv.decideRedraw();
                    const sb = tv.scrollback();
                    s.terms.sbTotal = sb.total;
                    s.terms.sbLen = sb.len;
                    s.terms.sbOffset = sb.offset;
                    s.termView.v = s.termView.v.scrolledTo(cast(int) sb.offset);
                }();

        // The wake this frame actually needs (`HST16`), asked rather than
        // fixed at startup: only a pane the ring is not driving wants one, so
        // a catalog with no terminal — every other page — parks on input
        // alone, and even the Terminal page stops ticking once its panes ride
        // the ring. `wakeIn` is a per-frame ask like `requestFrame`, so
        // nothing has to cancel it when the last tab closes.
        static if (__traits(compiles, (ref H hh) { hh.wakeIn(ptyPollInterval); }))
            if (polledPanes > 0)
                h.wakeIn(ptyPollInterval);

        // Focus edges, to the active tab only — the pane either has the
        // keyboard or it does not; background tabs were never focused.
        const focusNow = terminalCaptures;
        if (focusNow != prevTermFocus)
        {
            prevTermFocus = focusNow;
            if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
                (() @trusted => tv.notifyFocus(focusNow))();
        }
    }

    /// One spawn: pre-opened here, where the host's metrics are — so the
    /// component's own open-failure path (which quits the application) can
    /// never run for a gallery tab. A failed pty reports and removes its tab.
    private void spawnOne(H)(ref H h)
    {
        const id = s.terms.spawn();
        if (id == 0)
            return;
        // `hold`: the component must never quit the gallery — the exit policy
        // (and its toggle) is the tab model's; the gallery draws its own bar.
        TerminalViewOptions o;
        o.exitBehavior = ExitBehavior.hold;
        o.internalScrollbar = false;
        // The GUI arm delivers pointer events; polling raylib as well would
        // select twice. The terminal arm has no pixels to poll.
        o.pollMouse = s.backend != Backend.gui;
        auto tv = store.create(id, o);
        if (tv is null)
        {
            s.terms.close(s.terms.active);
            return;
        }

        // The pane's cell size: last paint's rect, or a first-frame estimate
        // from the same numbers the layout will use (the grid follows the
        // real rect one frame later either way).
        ushort cols = s.terms.paneCols;
        ushort rows = s.terms.paneRows;
        if (cols == 0 || rows == 0)
        {
            const w = s.contentWidth - 2;
            const ph = paneHeight(s) - 2;
            cols = cast(ushort) (w > 1 ? w : 1);
            rows = cast(ushort) (ph > 1 ? ph : 1);
        }

        bool ok;
        static if (__traits(compiles, { auto c_ = h.canvas; auto f_ = c_.fonts; }))
            ok = () @trusted {
                auto c = h.canvas;
                return tv.open(c.fonts, cols, rows);
            }();
        else static if (reportsCellPixels!(typeof(h)))
            // Native arm: pixels, and `PointerUnit.pixels` is already the
            // gallery's `RunConfig`, so `handle` feeds `pointerInPane` in
            // the same unit. `pollMouse` is off because `backend` is gui.
            ok = (() @trusted => tv.openPixels(cols, rows, h.cellWidth, h.cellHeight))();
        else
            ok = (() @trusted => tv.openCore(cols, rows, 1, 1))();
        if (!ok)
        {
            (() @trusted => store.closeFor(id))();
            s.terms.close(s.terms.active);
            s.toastText = "terminal · could not open a pty";
            s.toast = typeof(s.toast).triggered(toastConfigFor(s.hasFrameClock));
            return;
        }

        // Hand this tab's pty to the host: as a stream source where the host
        // reads them (output-latency.md `OPL1`), else to a daemon on the
        // loop's own scope (`TVW8`/`HST15`) — the embedder's half of the
        // hookup, which the component's DDoc names this application for. Its
        // per-frame `pump()` then reads nothing, and bytes wake the loop
        // instead of a tick finding them.
        // Where any piece is missing (a blocking arm, the recorder) this
        // declines and the sync path stays, which is why nothing branches on
        // the answer here — `ringPumped` is asked per frame instead.
        (() @trusted => tv.startReading(h))();
    }

    /// Down/up inside whichever half has the keyboard: the page list moves the
    /// selection, the page scrolls.
    private void moveWithin(int delta) @safe
    {
        if (s.region == Region.nav)
        {
            const n = cast(long) pages.length;
            const at = (cast(long) s.page + delta % n + n) % n;
            return setPage(cast(size_t) at);
        }
        scrollContent(delta);
    }

    private void scrollInspector(int delta) @safe
        => dock.nudge(paneInsp, 0, delta);

    private void scrollContent(int delta) @safe
        => dock.nudge(paneContent, 0, delta);

    private void setPage(size_t to) @safe
    {
        if (to >= pages.length || to == s.page)
            return;
        // Leaving Overlays ends a press on its demo: the release will come
        // to another page, and its dock must not keep the capture.
        if (s.page == overlaysPageIndex)
            cancelOverlayPress(s);
        s.overlayMenuShown = false; // until this page paints it
        s.page = to;
        // Coming back to Overlays, its open menu is not on screen until the
        // page paints: until then no press arms an item or counts as
        // outside it (`DSM9`).
        if (to == overlaysPageIndex && s.overlayMenuOpen)
            s.overlayMenuFresh = true;
        dock.reveal(paneNav, Rect(0, cast(int) to, 1, 1));
        // A new page starts at its top. Carrying the previous page's offset
        // would land a short page scrolled past its own end. The bar's own
        // state — hover, animation width — is kept: the pointer has not moved.
        dock.scrollTo(paneContent, 0, 0);
        // The inspector's dump is a new document too.
        dock.scrollTo(paneInsp, 0, 0);
    }

    /**
    Moves the live profile one step narrower (`delta > 0`) or wider, clamped
    between `baseline` and the ceiling the gallery was started with: the
    switch previews less than the target can show, never more.
    */
    private void stepProfile(int delta) @safe
    {
        const to = cast(int) s.profile + delta;
        if (to < cast(int) s.profileCeiling || to > cast(int) ProfileChoice.max)
            return;
        s.profile = cast(ProfileChoice) to;
        s.toastText = "profile · " ~ profileChoiceNames[s.profile];
        s.toast = typeof(s.toast).triggered(toastConfigFor(s.hasFrameClock));
    }

    private void cycleTheme(int delta) @safe
    {
        const n = cast(long) themeNames.length;
        selectTheme(cast(size_t)((cast(long) s.themeIndex + delta % n + n) % n));
    }

    /**
    The surface switched between light and dark (`INP22`) — a terminal
    reporting it, when it answered for mode 2031 and the probe negotiated it.
    The theme follows to its sibling on the other side
    (`sparkles.ui.theme_schemes`); a theme with no sibling in the set stays,
    and the toast says so rather than leaving a light terminal dark in
    silence. A terminal that cannot report stays on the chosen theme.
    */
    private void onColorScheme(in ColorSchemeEvent c) @safe
    {
        import sparkles.base.term_color : Color;
        import sparkles.ui.style : ColorScheme, schemeForBackground;
        import sparkles.ui.theme_schemes : themeForScheme;

        const bg = s.theme.defaultBg;
        const isDark = bg.kind != Color.Kind.rgb
            || schemeForBackground(bg.rgb) == ColorScheme.dark;
        bool unmatched;
        const want = themeForScheme(s.themeName, isDark, c.dark, unmatched);
        if (unmatched)
        {
            s.toastText = s.themeName ~ " has no " ~ (c.dark ? "dark" : "light") ~ " sibling";
            s.toast = typeof(s.toast).triggered(toastConfigFor(s.hasFrameClock));
            return;
        }
        foreach (i, n; themeNames)
            if (n == want && i != s.themeIndex)
                return selectTheme(i);
    }

    private void selectTheme(size_t to) @safe
    {
        s.useFileTheme = false; // a chosen built-in replaces a loaded file
        s.themeIndex = to % themeNames.length;
        s.toastText = "theme · " ~ s.themeName;
        s.toast = typeof(s.toast).triggered(toastConfigFor(s.hasFrameClock));
    }

    // ── pointer ─────────────────────────────────────────────────────────────

    private void onPointer(H)(ref H h, in PointerEvent device)
    {
        // Hit targets come from the frames the painter used, so painted and
        // clickable cannot drift. Rebuilding the tree here costs one extra
        // layout per pointer event and buys the invariant outright.
        auto tree = view(h);
        auto frames = layout(tree,
            Constraints(maxW: s.surface.width, maxH: s.surface.height), measureOf(h));
        const targets = hoverTargets(tree, frames);
        PointerEvent p = device;
        if (s.guiCellW > 0 && s.guiCellH > 0)
        {
            p.pos = Point(device.pos.x / s.guiCellW,
                device.pos.y / s.guiCellH);
            s.guiPointerY = device.pos.y;
            s.guiPointerX = device.pos.x;
        }
        else
            s.guiPointerY = s.guiPointerX = int.min;

        // A terminal drag owns motion and release before the dock or the
        // showing page can consume them, even after a page/tab change.
        if (termDragActive && (p.action == PointerAction.drag || (p.action == PointerAction.release
                && p.button == PointerButton.left) || p.action == PointerAction.leave))
        {
            if (auto tv = store.byId(termDragPaneId))
            {
                const origin = (() @trusted => tv.paneOrigin)();
                auto rel = PointerEvent(action: device.action,
                    button: device.button, mods: device.mods,
                    pos: Point(device.pos.x - origin.x, device.pos.y - origin.y));
                (() @trusted => tv.pointerInPane(rel))();
            }
            // Only the release ends it: a `leave` forgets the position, and the
            // release that follows still belongs to the pane's selection.
            if (p.action == PointerAction.release)
            {
                termDragActive = false;
                termDragPaneId = 0;
            }
            s.hover.update(p, targets);
            reportPointerShape(h);
            return;
        }

        // A left press anywhere is a new gesture: the item the Overlays
        // page remembered from an earlier press, perhaps on that page before
        // a page switch, is forgotten; that page records it again if the
        // press is its own. A pointer leaving the window cancels the press,
        // whichever page is showing when it leaves.
        if ((p.action == PointerAction.press && p.button == PointerButton.left)
            || p.action == PointerAction.leave)
            s.overlayPressItem = size_t.max;

        // The dock's dividers first (`DCK13`): a press on the seam between
        // two panes starts a resize, and a live resize owns the pointer
        // wherever it strays. Every other event falls straight through —
        // the container's pane routes are ignored, because the gallery's
        // own hover/press machinery below IS the pane handling.
        const route = dock.handle(Event(device));
        if (route.relayout)
            reflexCentre();
        if (route.kind == RouteKind.container)
        {
            s.hover.update(p, targets);
            reportPointerShape(h);
            return;
        }

        // …then the showing page's own affordances, which know geometry the
        // shell does not.
        if (pages[s.page].onPointer !is null
            && pages[s.page].onPointer(s, p, tree, frames))
        {
            s.hover.update(p, targets);
            reportPointerShape(h);
            return;
        }

        // Inside the terminal pane. The GUI arm forwards pane pixels to
        // `pointerInPane` (selection, link hover, and a tracking program —
        // one event, not also `sendPointer`). The terminal arm stays on
        // `sendPointer`, in cells, which writes nothing unless the program
        // asked for reporting, so click-to-focus and hover continue below.
        if (s.page == terminalPageIndex && s.terms.any)
        {
            const paneRect = rectOf(tree, frames, s.hitOf(termPaneKey));
            if (paneRect.width > 0 && paneRect.contains(p.pos))
                if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
                {
                    if (s.backend == Backend.gui && !tv.s.childExited)
                    {
                        const origin = (() @trusted => tv.paneOrigin)();
                        auto rel = PointerEvent(action: device.action,
                            button: device.button, mods: device.mods,
                            pos: Point(device.pos.x - origin.x,
                                device.pos.y - origin.y));
                        (() @trusted => tv.pointerInPane(rel))();
                        if (device.action == PointerAction.press)
                        {
                            s.terms.focused = true;
                            if (device.button == PointerButton.left)
                            {
                                termDragActive = true;
                                termDragPaneId = s.terms.tabs[s.terms.active].id;
                            }
                        }
                        // Cleared only after forwarding, so the pane sees
                        // the release that ends its selection even outside.
                        if (device.action == PointerAction.release
                            && device.button == PointerButton.left)
                        {
                            termDragActive = false;
                            termDragPaneId = 0;
                        }
                        s.hover.update(p, targets);
                        reportPointerShape(h);
                        return;
                    }
                    const rel = PointerEvent(action: p.action,
                        button: p.button, mods: p.mods,
                        pos: Point(p.pos.x - paneRect.x, p.pos.y - paneRect.y));
                    if ((() @trusted => tv.sendPointer(rel))())
                    {
                        if (p.action == PointerAction.press)
                            s.terms.focused = true;
                        s.hover.update(p, targets);
                        reportPointerShape(h);
                        return;
                    }
                }
        }

        scope (exit)
            reportPointerShape(h);

        final switch (p.action)
        {
            case PointerAction.move:
                s.hover.update(p, targets);
                return;
            case PointerAction.drag:
                s.hover.update(p, targets);
                // A drag belongs to whatever the press captured, not to
                // whatever is under the pointer now — which is the whole point
                // of `CaptureState`, and the reason a divider does not let go
                // when you drag past the pane beside it.
                if (s.capture.ownedBy(s.hitOf(dividerKey)))
                    s.split = s.split.draggedTo(p.pos.x, splitMin,
                        splitMax(s.contentWidth - 1));
                return;
            case PointerAction.leave:
                s.hover.update(p, targets);
                s.press = s.press.cancelled;
                s.capture = s.capture.released;
                s.split = s.split.released;
                return;
            case PointerAction.press:
                s.hover.update(p, targets);
                s.press = s.press.pressed(s.hover.hot);
                if (s.hover.isHot(s.hitOf(dividerKey)))
                {
                    s.capture = s.capture.capturedBy(s.hitOf(dividerKey));
                    s.split = s.split.started(p.pos.x);
                }
                return;
            case PointerAction.release:
                s.hover.update(p, targets);
                s.press = s.press.released(s.hover.hot);
                s.capture = s.capture.released;
                s.split = s.split.released;
                activate(s.press.activated);
                return;
        }
    }

    /// What a completed press on `id` does. A release over a $(I different)
    /// target than the press activates nothing — `PressState` already refused
    /// it, and this only ever sees ids that survived that rule.
    private void activate(size_t id) @safe
    {
        if (id == 0)
            return;

        // A completed press outside the Terminal page's own chrome takes the
        // keyboard back from a focused terminal — clicking the catalog means
        // using it. Its tabs and buttons keep the capture (VSCode's shape:
        // switching tabs moves the focus, it does not drop it).
        if (s.terms.focused && !terminalOwns(s, id))
            s.terms.focused = false;

        size_t page;
        if (s.hits.find(navKey).indexOf(id, page))
        {
            s.region = Region.nav;
            return setPage(page);
        }

        // The inspector panel's own rows: select, and fold a container.
        if (inspectorActivate(s, id))
            return;

        // Anything else belongs to the page. The shell does not know what a
        // theme row or a tab is, and does not import a page to find out.
        if (pages[s.page].onActivate !is null && pages[s.page].onActivate(s, id))
            s.region = Region.content;
    }

    private void onWheel(H)(ref H h, in WheelEvent device)
    {
        noteHost(h);
        WheelEvent w = device;
        if (s.guiCellW > 0 && s.guiCellH > 0)
            w.pos = Point(device.pos.x / s.guiCellW,
                device.pos.y / s.guiCellH);

        // Over the terminal pane the wheel belongs to the application when
        // it tracks the mouse; otherwise it walks the scrollback — either
        // way, not the gallery's document. The GUI arm does both through
        // `wheelInPane`. The terminal arm stays on `sendWheel`, in cells.
        if (s.page == terminalPageIndex && s.terms.any && s.hover.isHot(s.hitOf(termPaneKey)))
        {
            if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
            {
                if (s.backend == Backend.gui && !tv.s.childExited)
                {
                    const origin = (() @trusted => tv.paneOrigin)();
                    WheelEvent rel = device;
                    rel.pos = Point(device.pos.x - origin.x,
                        device.pos.y - origin.y);
                    (() @trusted => tv.wheelInPane(rel))();
                    return;
                }
                if ((() @trusted => tv.sendWheel(w.dy,
                        w.pos.x - s.terms.paneX, w.pos.y - s.terms.paneY))())
                    return;
            }
            return scrollTerminal(w.dy);
        }

        // The producer already multiplied by `linesPerNotch`; multiplying again
        // here is the bug `INP12` names. Geometry comes from the dock's pane
        // frames, including the reserved bar gutters. `SCV14`: the pane's axis
        // takes the event whole — a notch glides where the target shows
        // fractions, lifted fingers fling — so it gets the event, not `dy`.
        const route = dock.handle(Event(device));
        const pane = route.kind == RouteKind.pane
            && (route.pane == paneInsp || route.pane == paneNav) ? route.pane : paneContent;
        dock.wheel(pane, w, scrollSeconds());
    }

    /// Scrolls the active terminal's viewport — negative into history.
    private void scrollTerminal(int deltaLines) @safe
    {
        if (!s.terms.any)
            return;
        if (auto tv = store.byId(s.terms.tabs[s.terms.active].id))
            (() @trusted => tv.scrollViewport(deltaLines))();
    }

    /**
    Asks the host for the pointer shape the interaction wants.

    A live grab outranks every hover, including one belonging to something
    else — otherwise the cursor flickers back to an arrow the moment a drag
    leaves the affordance that started it. Re-asserted on every event rather
    than only on change, because some terminals reset the pointer themselves
    when a drag begins and a repeated OSC 22 is a few idempotent bytes.
    */
    private void reportPointerShape(H)(ref H h)
    {
        h.pointerShape(wantedShape());
    }

    /**
    The frame's one wanted pointer shape (`INP29`), composed from the
    gallery's one table ($(LREF affordanceOf)): a press the gallery holds
    keeps its element's shape until release, wherever the pointer goes; then
    the dock's (its dividers and pane bars, grabbed or hovered), the Dock
    page's own container, the page bars and the Split divider; otherwise
    the element under the pointer's, and `default` over nothing.
    */
    PointerShape wantedShape() const @safe
    {
        if (s.press.armed != 0)
        {
            const held = affordanceOf(s, s.press.armed);
            if (held != Affordance.inert)
                return shapeOf(held, true);
        }
        const ds = dock.shape();
        if (ds != PointerShape.default_)
            return ds;
        if (s.page == dockPageIndex && (s.dock.resizing || s.dock.dragHint().active
                || s.hover.isHot(s.hitOf(dockAreaKey))))
        {
            const pageDock = s.dock.shape();
            if (pageDock != PointerShape.default_)
                return pageDock;
        }
        const overDivider = s.pointerAffordances && s.hover.isHot(s.hitOf(dividerKey));
        const bars = wantedPointerShape(s.split, overDivider,
            s.demoView.v, s.demoView.h, s.chromeView.v, s.componentBars[0].v,
            s.componentBars[1].v, s.componentBars[2].v, s.componentBars[3].v,
            s.termView.v);
        if (bars != PointerShape.default_)
            return bars;
        return shapeOf(affordanceOf(s, s.hover.hot), false);
    }

    // ── views ───────────────────────────────────────────────────────────────

    private uint shellHeader(ref Builder b) @safe
    {
        const title = b.add(Widget(
            kind: WidgetKind.text,
            text: "sparkles:ui",
            slot: Slot.chromeAccent,
            textStyle: TextStyle(bold: true),
        ));
        const blurb = b.add(Widget(
            kind: WidgetKind.text,
            text: pages[s.page].blurb,
            slot: Slot.chrome,
        ));
        // The toast takes the header's centre when it is up, so a theme change
        // is legible without a second band appearing and shifting the layout.
        uint[] centre;
        if (s.toast.visible)
            centre ~= b.add(Widget(
                kind: WidgetKind.text,
                text: s.toastText,
                slot: Slot.chromeAccent,
                textStyle: TextStyle(bold: true),
            ));

        // The profile rides beside the theme — both are "what this frame is
        // painted as", and a narrowed frame must say so or it reads as a bug.
        const themeTag = b.add(Widget(
            kind: WidgetKind.text,
            text: s.themeName
                ~ (s.emulator == EmulatorChoice.none ? ""
                    : " · " ~ emulatorChoiceNames[s.emulator])
                ~ (s.profile == ProfileChoice.native ? ""
                    : " · " ~ profileChoiceNames[s.profile]),
            slot: Slot.chrome,
        ));

        // Segments are dropped by priority as the surface narrows, rather than
        // squeezed into each other: the layout engine reclaims overflow by
        // shrinking allocations, and a shrunk text run still paints its whole
        // string — so three segments that no longer fit overprint. The title
        // always survives; the blurb goes first, the theme name next.
        //
        // The toast counts as one of them. It takes the centre and is the more
        // urgent thing to read, so it displaces the blurb rather than being
        // added beside it — which is what it did at first, overprinting both.
        uint[] leading = [title];
        if (s.surface.width >= 56 && !s.toast.visible)
            leading ~= blurb;
        uint[] trailing;
        if (s.surface.width >= 40)
            trailing ~= themeTag;

        return headerBar(b, leading, centre, trailing);
    }

    private uint navPane(ref Builder b) @safe
    {
        const focused = s.region == Region.nav;
        auto rows = new uint[](pages.length);
        foreach (i, ref p; pages)
        {
            const id = s.hitOf(navKey, i);
            const selected = i == s.page;
            const hot = s.pointerAffordances && s.hover.isHot(id);
            const caption = b.add(Widget(
                kind: WidgetKind.text,
                text: p.title,
                slot: selected ? Slot.chromeAccent : (hot ? Slot.code : Slot.muted),
                textStyle: TextStyle(bold: selected),
            ));
            const marker = b.add(Widget(
                kind: WidgetKind.text,
                // The selection marker is text, not a background: it survives a
                // theme whose `selection` slot is barely distinguishable, and it
                // is visible on a terminal with no colour at all.
                text: selected ? (focused ? "▸ " : "· ") : "  ",
                slot: selected ? Slot.chromeAccent : Slot.muted,
            ));
            rows[i] = b.add(Widget(
                kind: WidgetKind.row,
                children: [marker, caption],
                width: SizeSpec.grow(),
                hitId: id,
                slot: selected ? Slot.selection : Slot.inherit,
                paintBackground: selected,
            ));
        }

        const list = b.add(Widget(
            kind: WidgetKind.column,
            children: rows,
            width: SizeSpec.grow(),
            padding: Insets(0, 0, 0, 1),
        ));
        const f = dock.scrollFrameOf(paneNav);
        const view_ = scrollView(b, list, cast(int) f.vExtents.viewport,
            ScrollState(dock.offsetV(paneNav)), keyNavScroll, dock.fracV(paneNav));
        b.nodes[view_].width = SizeSpec.fixed(f.content.width);
        const bar = verticalBar(b, dock.scrollOf(paneNav),
            BarGeometry.ofFrame(f.vExtents), 0);
        const inner = b.add(Widget(
            kind: WidgetKind.row,
            children: [view_, bar],
            width: SizeSpec.fixed(s.navCols),
        ));
        return b.add(Widget(
            kind: WidgetKind.column,
            children: [inner],
            // The dock's arranged width, not the nominal constant — this is
            // the pane the divider beside it resizes.
            width: SizeSpec.fixed(s.navCols),
            height: SizeSpec.grow(),
            clipY: true,
            clipX: true,
            decoration: Decoration(
                borderWidth: Insets(0, 1, 0, 0),
                borderStyle: BorderStyle.solid,
                borderSlot: Slot.border,
            ),
        ));
    }

    /**
    The inspector panel: the pre-built, pre-measured body in a scroll viewport
    with its own bar, in a fixed-width column bordered on the left — the
    sidebar's mirror image, down to the padding.
    */
    private uint inspectorPane(ref Builder b, uint bodyRoot, int viewport) @safe
    {
        const view_ = scrollView(b, bodyRoot, viewport,
            ScrollState(dock.offsetV(paneInsp)), keyInspScroll, dock.fracV(paneInsp));
        const f = dock.scrollFrameOf(paneInsp);
        const bar = verticalBar(b, dock.scrollOf(paneInsp),
            BarGeometry.ofFrame(f.vExtents), s.hitOf(inspectorBarKey));
        const inner = b.add(Widget(
            kind: WidgetKind.row,
            children: [view_, bar],
        ));
        return b.add(Widget(
            kind: WidgetKind.column,
            children: [inner],
            width: SizeSpec.fixed(s.inspCols),
            height: SizeSpec.grow(),
            padding: Insets(0, 0, 0, 1),
            clipX: true,
            clipY: true,
            decoration: Decoration(
                borderWidth: Insets(0, 0, 0, 1),
                borderStyle: BorderStyle.solid,
                borderSlot: Slot.border,
            ),
        ));
    }

    private uint contentPane(ref Builder b, uint pageRoot, int viewport) @safe
    {
        const view_ = scrollView(b, pageRoot, viewport,
            ScrollState(dock.offsetV(paneContent)), keyContentScroll,
            dock.fracV(paneContent));

        // The gutter is always there; only the bar inside it comes and goes. A
        // track beside content that fits says nothing, but a gutter that
        // appeared with it would reflow the whole page sideways the moment it
        // grew past the viewport (`GalleryState.contentWidth`).
        const f = dock.scrollFrameOf(paneContent);
        const bar = verticalBar(b, dock.scrollOf(paneContent),
            BarGeometry.ofFrame(f.vExtents), s.hitOf(contentBarKey));

        return b.add(Widget(
            kind: WidgetKind.row,
            children: [view_, bar],
            width: SizeSpec.grow(),
            height: SizeSpec.grow(),
        ));
    }

    private uint statusBar(ref Builder b) @safe
    {
        import sparkles.base.text.grapheme : visibleWidth;

        enum string helpText = "? keys   q quit";
        const region = s.region == Region.nav ? "pages" : "page";

        // What the bar can hold: the surface less its one-cell padding each
        // side, the region label, and the help chip with its gap — which is
        // never dropped, because it is the way to every binding a full bar
        // had no room for.
        long budget = cast(long) s.surface.width - 2 - visibleWidth(region)
            - 1 - visibleWidth(helpText);

        uint[] hints;
        hints ~= b.add(Widget(
            kind: WidgetKind.text,
            text: region,
            slot: Slot.chromeAccent,
            textStyle: TextStyle(bold: true),
        ));
        // The showing page's rows, straight from the one table — the prose
        // copy this used to be could drift from the handlers; a listing
        // cannot. One chip per command (the first spelling wins), so `+`
        // and `=` do not both claim a chip in a one-line bar.
        //
        // Only as many as FIT, in table order. A row that overflows does not
        // clip its texts, it shrinks them — and a text painted at its full
        // length into a box a cell narrower overwrites its neighbour, which
        // is how the Terminal page's bar read "pagesn new shelx close shel…"
        // in both targets. A dropped chip is still on `?`.
        bool[GalleryCommand.max + 1] seenCmd;
        foreach (ref bnd; reachableBindings())
            if (bnd.scope_ == pages[s.page].scope_
                && bnd.scope_ != GalleryScope.always && !seenCmd[bnd.cmd])
            {
                seenCmd[bnd.cmd] = true;
                const hint = chordText(bnd.path[0]) ~ " " ~ bnd.desc;
                const need = 1 + visibleWidth(hint); // the gap before it, then it
                if (need > budget)
                    break;
                budget -= need;
                hints ~= b.add(Widget(kind: WidgetKind.text, text: hint,
                    slot: Slot.chrome));
            }

        const help = b.add(Widget(
            kind: WidgetKind.text,
            text: helpText,
            slot: Slot.chrome,
        ));
        return headerBar(b, hints, null, [help]);
    }

    /**
    The bindings reachable in the current context, in resolution order —
    what the help overlay and the status bar render, straight from the one
    table. `contentRegion` is forced for the status bar (page keys are
    worth showing from the nav too) and live for the overlay.
    */
    private Binding[] listedBindings(bool contentRegion) const @safe
    {
        Binding[] listed;
        bindingsAt(listed, GalleryContext(pageScope: pages[s.page].scope_,
            contentRegion: contentRegion));
        return listed;
    }

    /// ditto — the status bar's cut.
    private Binding[] reachableBindings() const @safe
        => listedBindings(true);

    /**
    The nav fallback's cut (`pageDeclinedFromNav`): the showing page's rows
    that still fire from the page list — those no shell row claims first.
    Empty in the content region, where the main listing already carries the
    page's rows; listed $(B after) the shell's, which is their resolution
    order there.
    */
    private Binding[] navFallbackRows() const @safe
    {
        Binding[] extra;
        if (s.region == Region.content)
            return extra;
        const first = listedBindings(false);
        foreach (ref bnd; listedBindings(true))
        {
            if (bnd.scope_ != pages[s.page].scope_
                || bnd.scope_ == GalleryScope.always)
                continue;
            bool shadowed;
            foreach (ref seen; first)
                // `acceptsTyped`-shaped: a shift-agnostic shell row claims
                // both spellings, so the page's row is dead in the nav
                // region whichever shift it names.
                if (acceptsTyped(seen.path[0], bnd.path[0]))
                {
                    shadowed = true;
                    break;
                }
            if (!shadowed)
                extra ~= bnd;
        }
        return extra;
    }

    /**
    The key guide's panel along the bottom edge (`LTN5`, `KBD1`): the
    lantern every Sparkles application opens on `?`, listing what is
    reachable right here.

    The listing IS the table (`KEY3`): the showing page's rows first, then
    the shell's, in resolution order; from the page list, the showing page's
    unshadowed keys that still fire (the fallback rung), after the shell's;
    and the terminal grab's keys, which route before the table — as rows the
    panel shows and nothing resolves.
    */
    private uint guideOverlay(ref Builder b, int width) @safe
    {
        Binding[] items = listedBindings(s.region == Region.content);
        items ~= navFallbackRows();
        Binding shown(Chord c, string desc)
        {
            Binding row;
            row.path[0] = c;
            row.scope_ = GalleryScope.shell;
            row.desc = desc;
            return row;
        }
        foreach (c; terminalGrabPolicy.release)
            items ~= shown(c, "give the keyboard back to the gallery");
        foreach (c; terminalGrabPolicy.passthrough)
            items ~= shown(c, "a focused terminal's scrollback");

        BoxLayout box;
        const panel = viewLantern(b, guideLabels, items, s.lantern.pending.length,
            width, box, Placement.classic, LanternStyle.init, scroll: s.lantern.scroll);
        // Bottom-aligned by the layout engine over a full-surface column, so
        // nothing here measures a label or a height.
        return b.add(Widget(
            kind: WidgetKind.column,
            children: [panel],
            width: SizeSpec.grow(),
            height: SizeSpec.grow(),
            alignY: Align.end,
        ));
    }

    /// How `h` measures text: `runApp`'s own choice.
    private static auto measureOf(H)(ref H h)
    {
        static if (__traits(hasMember, H, "textMeasure"))
            return h.textMeasure();
        else
            return CellMeasure.init;
    }

    /// The Text page's note is laid out by the paragraphs it is painted from.
    private void syncNote(M)(ref M tm)
    {
        import sparkles.ui.paragraph : hasParagraphs;

        s.textDemo.note.context.options.wrapCells = noteWidth(s);
        static if (hasParagraphs!M)
            if (s.textDemo.note.context.layouts.host !is tm.paragraphs)
            {
                s.textDemo.note.context.layouts.host = tm.paragraphs;
                s.textDemo.note.context.forget();
            }
    }

    private int measureHeight(M)(ref Builder b, uint root, int width, ref M tm)
    {
        // A throwaway layout of the page subtree alone. It is the same engine
        // and the same constraints the real pass uses, so the number is the one
        // the frame will actually have — not an estimate the scrollbar would
        // then contradict.
        auto probe = WidgetTree(b.nodes, root);
        return layout(probe, Constraints(maxW: width), tm)[root].rect.height;
    }
}

private auto rgbOr(C)(in C c, ubyte r, ubyte g, ubyte bl) @safe
{
    import sparkles.base.term_color : Color, RgbColor;

    return c.kind == Color.Kind.rgb ? c.rgb : RgbColor(r, g, bl);
}

/// `a` blended toward `b` by `t` — hue's scrollbar color recipe, over the
/// page colors so the rail follows the theme.
private auto mixRgb(C)(in C a, in C b, float t) @safe
    => C(cast(ubyte)(a.r + (b.r - a.r) * t),
        cast(ubyte)(a.g + (b.g - a.g) * t),
        cast(ubyte)(a.b + (b.b - a.b) * t));

// ---------------------------------------------------------------------------
// Tests — the whole shell, headless, through the recording host.
// ---------------------------------------------------------------------------

version (unittest)
{
    import pages.themes_page : themeAt;
    import sparkles.ui_app.record : RecordingHost;
    import sparkles.ui_app.run_app : runAppRecorded;
    import sparkles.input : charEvent, keyEvent, Mods, PointerButton;
    import sparkles.ui_app.host : RunConfig;

    // A run at a given surface, with the shell's own default state.
    // Attributes are explicit: a non-templated helper does NOT infer them, so
    // an unannotated one is `@system` and drags every unittest calling it out
    // of `@safe` — the lesson `record.d` already wrote down.
    private RecordingHost drive(ref Gallery g, in Event[] script,
        int cols = 80, int rows = 24) @safe
    {
        return runAppRecorded(g, RunConfig.init, script,
            (ref RecordingHost h) { h.size = sizeOf(cols, rows); });
    }

    private auto sizeOf(int w, int h) @safe pure nothrow @nogc
    {
        import sparkles.ui.geometry : Size;

        return Size(w, h);
    }
}

@("ui_gallery.gallery.isAComponent")
@safe unittest
{
    import sparkles.ui_app.record : RecordingHost;
    import sparkles.ui_app.run_app : enforceAppFor;

    // The concept, checked against the host every test drives it on. A member
    // template that failed to instantiate would otherwise surface as a
    // mysterious "not a component" at the call site.
    static assert(enforceAppFor!(Gallery, RecordingHost));
}

@("ui_gallery.gallery.drawsBeforeAnythingHappensToIt")
@safe unittest
{
    Gallery g;
    auto rec = drive(g, Event[].init);

    assert(rec.frames.length == 1, "one frame before any input");
    assert(!rec.frames[0].skipped);
    // The page fill, then the shell. A frame carrying only the fill would mean
    // the tree never reached the display list.
    assert(rec.frames[0].ops.length > 1);
}

@("ui_gallery.gallery.quits")
@safe unittest
{
    // `runRecorded` stops at the quit, so this needs no padding — and the two
    // spellings of "go away" both work.
    Gallery g;
    assert(drive(g, [charEvent('q'), charEvent('j')]).quitRequested);

    Gallery g2;
    assert(drive(g2, [keyEvent(Key.escape)]).quitRequested);
}

@("ui_gallery.gallery.aPageKeyWorksFromEitherRegion")
@safe unittest
{
    import registry : pageIndexOf;
    import pages.dock_page : docPane, notesPane, sidePane;

    // The reported defect: the status bar lists a page's keys unconditionally,
    // but in the nav region the page was never asked, so every advertised key
    // was inert until the reader happened to discover Tab.
    Gallery g;
    g.s.page = pageIndexOf("dock");
    assert(g.s.region == Region.nav, "the shell starts on the page list");

    drive(g, [charEvent('f')]);        // focus the next pane: doc -> sidebar
    assert(g.s.dock.focused == sidePane, "a page key reaches the page from nav");

    drive(g, [charEvent('f')]);        // and back onto the tabbed group
    assert(g.s.dock.focused == docPane);

    drive(g, [charEvent('.')]);        // the tab route, from the nav region
    assert(g.s.dock.focused == notesPane);

    const wide = g.s.dock.paneExtent(sidePane);
    drive(g, [charEvent('h')]);
    assert(g.s.dock.paneExtent(sidePane) < wide, "and the resize route");
}

@("ui_gallery.gallery.theNavRegionKeepsItsOwnKeysFromThePage")
@safe unittest
{
    import registry : pageIndexOf;

    // The other half of the rule: the page is asked LAST in the nav region, so
    // a page that binds a key the shell uses cannot take the list's keys away.
    // The tree page owns the arrows in the content region; from the nav region
    // they must still move between pages.
    Gallery g;
    g.s.page = pageIndexOf("tree");
    const was = g.s.page;
    drive(g, [keyEvent(Key.right)]);
    assert(g.s.page != was, "the arrows still walk the page list");

    drive(g, [keyEvent(Key.down)]);
    assert(g.s.region == Region.nav, "and down moves the selection, not focus");
}

@("ui_gallery.gallery.tabSwitchesTheFocusedRegion")
@safe unittest
{
    Gallery g;
    assert(g.s.region == Region.nav);
    drive(g, [keyEvent(Key.tab)]);
    assert(g.s.region == Region.content);
    drive(g, [keyEvent(Key.tab)]);
    assert(g.s.region == Region.nav);
}

@("ui_gallery.gallery.themeCyclingChangesWhatIsPainted")
@safe unittest
{
    // Not "the name changed" — the ops changed. This is the assertion that
    // would fail if the theme were resolved once at startup, which is the whole
    // reason the component declares `theme`.
    Gallery g;
    const before = g.theme.pageBg;
    auto rec = drive(g, [charEvent(']')]);

    assert(g.s.themeIndex == 8);
    assert(g.theme.pageBg != before || g.theme.palette != AppTheme.init.palette);

    // The page fill is op 0 on every frame; its background is the theme's.
    const first = rec.frames[0].ops[0].visual.bg;
    const last = rec.frames[$ - 1].ops[0].visual.bg;
    assert(first != last, "the page background follows the selected theme");
}

@("ui_gallery.gallery.themeCyclingWraps")
@safe unittest
{
    Gallery g;
    g.s.themeIndex = 0;
    drive(g, [charEvent('[')]);
    assert(g.s.themeIndex == themeNames.length - 1, "backwards from the first wraps");
    drive(g, [charEvent(']')]);
    assert(g.s.themeIndex == 0);
}

@("ui_gallery.gallery.questionMarkOpensTheKeyGuide")
@safe unittest
{
    // `?` opens the lantern (`KBD1`) without running anything, and the next
    // command closes it and runs — the guide is a hint, not a modal (`LTN`).
    Gallery g;
    const page = g.s.page;
    drive(g, [charEvent('?')]);
    assert(g.s.lantern.shown);
    assert(g.s.page == page, "the reveal row runs nothing");

    drive(g, [keyEvent(Key.right)]);
    assert(!g.s.lantern.shown, "a command closes the guide…");
    assert(g.s.page != page, "…and runs");
}

@("ui_gallery.gallery.escapeClosesTheGuideRatherThanQuitting")
@safe unittest
{
    // Dismiss is a chain, and the guide is the innermost link: the first
    // Escape closes it, the second quits.
    Gallery g;
    auto rec = drive(g, [charEvent('?'), keyEvent(Key.escape)]);
    assert(!g.s.lantern.shown);
    assert(!rec.quitRequested, "the guide consumed the dismissal");
}

@("ui_gallery.gallery.theInspectorPanelSitsBesideThePageItDumps")
@safe unittest
{
    // The reason the inspector stopped being a page: its subject was never on
    // screen while its dump was. As a panel the two share the frame — the
    // tree carries the page AND a dump that names it.
    Gallery g;
    g.s.page = 1; // Primitives
    drive(g, [charEvent('|')], 120, 40);
    assert(g.s.inspectorOpen && g.s.inspectorVisible);

    RecordingHost h;
    h.size = sizeOf(120, 40);
    auto tree = g.view(h);
    bool title;
    foreach (ref n; tree.nodes)
        foreach (ref sp; n.spans)
            title |= sp.text == "inspector · Primitives";
    assert(title, "the panel is in the frame and names the page beside it");

    // The page narrowed to make room, and the second press closes it again.
    assert(g.s.contentWidth
        == 120 - (navWidth + 1) - (inspectorWidth + 1) - scrollGutter);
    drive(g, [charEvent('|')], 120, 40);
    assert(!g.s.inspectorOpen);
}

@("ui_gallery.gallery.theInspectorFollowsThePage")
@safe unittest
{
    import registry : pageIndexOf;

    // Moving pages re-aims the dump at the new subject and rewinds it — the
    // dump is a new document, not the old one scrolled somewhere.
    Gallery g;
    g.s.inspectorOpen = true;
    g.s.page = pageIndexOf("primitives");
    RecordingHost first;
    first.size = sizeOf(120, 40);
    g.view(first);
    g.dock.scrollTo(Gallery.paneInsp, 0, 12);
    drive(g, [keyEvent(Key.right)], 120, 40);

    import std.algorithm.searching : canFind;

    RecordingHost h;
    h.size = sizeOf(120, 40);
    auto tree = g.view(h);
    bool subject;
    foreach (ref n; tree.nodes)
        foreach (ref sp; n.spans)
            subject |= sp.text.canFind(pages[g.s.page].title);
    assert(subject, "the panel names the page now showing");
    assert(g.dock.offsetV(Gallery.paneInsp) == 0,
        "a new subject starts at its top");
}

@("ui_gallery.gallery.theWheelOverTheInspectorScrollsTheDumpNotThePage")
@safe unittest
{
    // The panel's columns are the surface's rightmost `inspectorWidth`; a
    // wheel there moves the dump and leaves the page alone — and vice versa.
    Gallery g;
    g.s.inspectorOpen = true;
    drive(g, [Event(WheelEvent(dy: 3, pos: Point(119, 10)))], 120, 40);
    assert(g.dock.offsetV(Gallery.paneInsp) > 0, "the dump scrolled");
    assert(g.dock.offsetV(Gallery.paneContent) == 0, "the page did not");

    const dumpAt = g.dock.offsetV(Gallery.paneInsp);
    drive(g, [Event(WheelEvent(dy: 3, pos: Point(40, 10)))], 120, 40);
    assert(g.dock.offsetV(Gallery.paneInsp) == dumpAt,
        "a wheel over the page leaves the dump");
}

@("ui_gallery.gallery.theInspectorBarIsGrabbable")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;

    // `UGL16`, on the panel's own bar: a press on its track jumps the dump.
    Gallery g;
    g.s.inspectorOpen = true;
    g.s.surface = sizeOf(120, 40);
    RecordingHost h;
    h.size = sizeOf(120, 40);
    auto tree = g.view(h);
    layout(tree, Constraints(maxW: 120, maxH: 40));
    const bar = g.dock.scrollFrameOf(Gallery.paneInsp).vTrack;
    assert(bar.width > 0, "the panel's bar is in the frame");

    const press = Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(bar.x + bar.width - 1, bar.y + bar.height / 2)));
    drive(g, [press], 120, 40);
    assert(g.dock.scrollOf(Gallery.paneInsp).v.dragging,
        "the press grabbed the bar");
    assert(g.dock.offsetV(Gallery.paneInsp) > 0, "…and jumped the dump");
}

version (unittest)
{
    private Event pointerAt(PointerAction a, int x, int y) @safe
        => Event(PointerEvent(action: a, button: PointerButton.left,
            pos: Point(x, y)));
}

@("ui_gallery.gallery.draggingTheNavDividerResizesTheSidebar")
@safe unittest
{
    // The seam between the sidebar and the page is the dock's divider: a
    // press on the gap column grabs it, the drag re-tiles, and the page's
    // width follows the same mirror every pure view reads.
    Gallery g;
    drive(g, [
        pointerAt(PointerAction.press, navWidth, 5),
        pointerAt(PointerAction.drag, 30, 5),
        pointerAt(PointerAction.release, 30, 5),
    ], 120, 40);

    assert(g.s.navCols == 30, "the sidebar followed the divider");
    assert(g.s.contentWidth == 120 - 31 - scrollGutter,
        "the page gave up exactly what the sidebar took");
    assert(!g.dock.resizing, "the release ended the grab");

    // The drag clamps at both ends: a third of the surface, and the floor.
    drive(g, [
        pointerAt(PointerAction.press, 30, 5),
        pointerAt(PointerAction.drag, 110, 5),
        pointerAt(PointerAction.release, 110, 5),
    ], 120, 40);
    assert(g.s.navCols == 120 / 3, "the ceiling held");

    drive(g, [
        pointerAt(PointerAction.press, 40, 5),
        pointerAt(PointerAction.drag, 2, 5),
        pointerAt(PointerAction.release, 2, 5),
    ], 120, 40);
    assert(g.s.navCols == navMinCols, "the floor held");
}

@("ui_gallery.gallery.aSidebarAtItsFloorKeepsItsCaptionsOffTheBorder")
@safe unittest
{
    import sparkles.ui.canvas : OpKind;
    import sparkles.base.text.grapheme : visibleWidth;

    // Dragged to its floor the sidebar is narrower than "Property tree".
    // The caption used to paint its full length anyway — over the bar's
    // gutter and the border that closes the pane — because the list's text
    // runs were cut by nothing narrower than the pane's own clip.
    Gallery g;
    auto rec = drive(g, [
        pointerAt(PointerAction.press, navWidth, 5),
        pointerAt(PointerAction.drag, 2, 5),
        pointerAt(PointerAction.release, 2, 5),
    ], 120, 40);
    assert(g.s.navCols == navMinCols);

    const listRight = navMinCols - gutterCells;
    bool sawCut;
    foreach (ref op; rec.frames[$ - 1].ops)
        if (op.kind == OpKind.textRun && op.rect.x < listRight
            && op.rect.y > 0 && op.rect.y < 39)
        {
            assert(op.rect.x + cast(int) visibleWidth(op.text) <= listRight,
                op.text);
            sawCut |= op.text == "Propert…";
        }
    assert(sawCut, "the long caption is there, cut to the list's width with an ellipsis");
}

@("ui_gallery.gallery.draggingTheInspectorDividerKeepsTheCentreFlexible")
@safe unittest
{
    // The inspector divider's BEFORE node is the flexible centre, and a
    // divider drag fixes its before node — the dock finding `reflexCentre`
    // answers. Without it, the page stops following the window the moment
    // this divider is touched.
    Gallery g;
    g.s.inspectorOpen = true;

    const div = 120 - inspectorWidth - 1;
    drive(g, [
        pointerAt(PointerAction.press, div, 5),
        pointerAt(PointerAction.drag, div - 7, 5),
        pointerAt(PointerAction.release, div - 7, 5),
    ], 120, 40);
    assert(g.s.inspCols == inspectorWidth + 7,
        "the panel took what the drag gave it");

    // Widen the window: every new column lands in the CENTRE — the sides
    // keep their dragged widths, which is what "flexible" means here.
    drive(g, [Event(ResizeEvent(sizeOf(140, 40)))], 140, 40);
    assert(g.s.inspCols == inspectorWidth + 7 && g.s.navCols == navWidth);
    assert(g.s.contentWidth
        == 140 - (navWidth + 1) - (g.s.inspCols + 1) - scrollGutter);
}

@("ui_gallery.gallery.aHiddenPaneComesBackAtItsDraggedWidth")
@safe unittest
{
    Gallery g;
    g.s.inspectorOpen = true;
    const div = 120 - inspectorWidth - 1;
    drive(g, [
        pointerAt(PointerAction.press, div, 5),
        pointerAt(PointerAction.drag, div - 6, 5),
        pointerAt(PointerAction.release, div - 6, 5),
        charEvent('|'),
    ], 120, 40);
    assert(!g.s.inspectorOpen);

    drive(g, [charEvent('|')], 120, 40);
    assert(g.s.inspectorOpen);
    assert(g.s.inspCols == inspectorWidth + 6,
        "the width survived the round trip");
}

@("ui_gallery.gallery.navRowsTileTheSidebarAndHitWhereTheyPaint")
@safe unittest
{
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.state : HoverState;

    // The `IXR27` invariant, on the shell's own chrome: the hit rects come from
    // the very frames the painter used, so a row cannot be clickable somewhere
    // it is not drawn.
    Gallery g;
    g.s.surface = sizeOf(80, 24);
    RecordingHost h;
    h.size = sizeOf(80, 24);
    auto tree = g.view(h);
    auto frames = layout(tree, Constraints(maxW: 80, maxH: 24));
    const targets = hoverTargets(tree, frames);

    HoverState hover;
    foreach (i, ref p; pages)
    {
        // Row i sits under the header band, one row per page.
        hover.update(PointerEvent(action: PointerAction.move,
            pos: Point(3, cast(int)(1 + i))), targets);
        assert(hover.hot == g.s.hitOf(navKey, i), "nav row " ~ p.title ~ " hit mismatch");
    }
}

@("ui_gallery.gallery.theShellsBandsTileTheSurfaceAndNeverOverlap")
@safe unittest
{
    import registry : pages;
    import sparkles.ui.geometry : Constraints;

    // The defect this rules out, found on a 12-row terminal: the sidebar's
    // natural height exceeded the surface, the root column reclaimed the
    // difference from the header, and the page was drawn on top of it. Bands
    // that tile — each starting where the last ended, together spanning the
    // surface — cannot express that.
    static immutable int[2][] surfaces =
        [[80, 24], [120, 40], [60, 12], [46, 8], [30, 6]];

    foreach (i, ref p; pages)
        foreach (ref wh; surfaces)
        {
            Gallery g;
            g.s.page = i;
            RecordingHost h;
            h.size = sizeOf(wh[0], wh[1]);
            auto tree = g.view(h);
            auto frames = layout(tree, Constraints(maxW: wh[0], maxH: wh[1]));

            // The root is the shell column (or the stack over it when the help
            // overlay is open, which it is not here).
            const bands = tree.nodes[tree.root].children;
            assert(bands.length == 3, "header, body, footer");

            int edge = frames[tree.root].rect.y;
            foreach (band; bands)
            {
                assert(frames[band].rect.y == edge,
                    p.title ~ ": the shell's bands overlap");
                edge += frames[band].rect.height;
            }
            assert(edge <= wh[1], p.title ~ ": the shell exceeds the surface");
            assert(frames[bands[0]].rect.height == 1, "the header is one row");
            assert(frames[bands[2]].rect.height == 1, "so is the status bar");
        }
}

@("ui_gallery.gallery.theContentBarIsGrabbable")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    // The bug this fixes: the shell drew a correct thumb over a bare
    // `ScrollState` and wired no pointer path at all, so the bar was a
    // picture. Press it, drag it, and the page must move.
    Gallery g;
    g.s.page = pageIndexOf("slots"); // long enough to overflow any surface

    RecordingHost h;
    h.size = sizeOf(96, 24);
    auto tree = g.view(h);
    auto frames = layout(tree, Constraints(maxW: 96, maxH: 24));
    const bar = rectOf(tree, frames, g.s.hitOf(contentBarKey));
    assert(!bar.empty, "the content bar is not painted");

    // A press near the bottom of the track jumps the thumb there…
    const low = Point(bar.x, bar.y + bar.height - 2);
    drive(g, [Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left, pos: low))], 96, 24);
    const jumped = g.dock.offsetV(Gallery.paneContent);
    assert(jumped > 0, "a press on the track moves the page");
    assert(g.dock.scrollOf(Gallery.paneContent).v.dragging,
        "…and takes the grab");

    // …a drag back to the top brings it home, even though the pointer has
    // left the bar's own column entirely.
    drive(g, [Event(PointerEvent(action: PointerAction.drag,
        button: PointerButton.left, pos: Point(2, bar.y)))], 96, 24);
    assert(g.dock.offsetV(Gallery.paneContent) < jumped,
        "the drag tracked the pointer");

    drive(g, [Event(PointerEvent(action: PointerAction.release,
        button: PointerButton.left, pos: Point(2, bar.y)))], 96, 24);
    assert(!g.dock.scrollOf(Gallery.paneContent).v.dragging);
    assert(g.s.capture.isFree, "the release freed the pointer for everything");
}

@("ui_gallery.gallery.aPressOnAnotherPageForgetsTheOverlaysItem")
@safe unittest
{
    import registry : pageIndexOf;

    // Press an Overlays item, switch pages and release there: the page never
    // sees that release. A press on the other page must still forget the
    // item, or a release back on Overlays would choose it.
    Gallery g;
    g.s.page = overlaysPageIndex;
    g.s.overlayPressItem = 1;
    g.s.page = pageIndexOf("dock");
    drive(g, [Event(PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(40, 10)))], 96, 24);
    assert(g.s.overlayPressItem == size_t.max);

    // The same for a pointer leaving the window while another page shows.
    g.s.overlayPressItem = 1;
    drive(g, [Event(PointerEvent(action: PointerAction.leave, pos: Point(-1, -1)))], 96, 24);
    assert(g.s.overlayPressItem == size_t.max, "a leave on another page cancels it");

    // Leaving Overlays mid-press cancels it there and then, its dock's
    // capture included: that release will come to another page. The press
    // is a real one, on the demo's divider, which the dock drags.
    import pages.overlays_page : filesCols;

    g.s.page = overlaysPageIndex;
    drive(g, [Event(PointerEvent(action: PointerAction.move, pos: Point(40, 10)))], 96, 24);
    // (the page lays its dock out when it handles a pointer event)
    g.s.overlayPressInDemo = true; // as the page's handler records it
    g.s.overlayButtonArmed = true;
    cast(void) g.s.overlayDock.handle(cast(const) Event(PointerEvent(
        action: PointerAction.press, button: PointerButton.left, pos: Point(filesCols, 1))));
    assert(g.s.overlayDock.resizing, "the divider took the press");
    g.setPage(pageIndexOf("dock"));
    assert(!g.s.overlayDock.resizing, "leaving the page ends the dock's drag");
    assert(!g.s.overlayPressInDemo && !g.s.overlayButtonArmed, "and the page's press");

    // And for the window losing focus, which also offers the menu that cause.
    g.s.overlayPressItem = 1;
    g.s.overlayButtonArmed = true;
    g.s.overlayPressSpent = true;
    g.s.overlayMenuOpen = true;
    g.s.overlayMenuFresh = false;
    drive(g, [Event(FocusEvent(focused: false))], 96, 24);
    assert(g.s.overlayPressItem == size_t.max, "focus out cancels the press");
    assert(!g.s.overlayButtonArmed, "and the trigger's, so its release opens nothing");
    assert(!g.s.overlayPressSpent, "and the next release is not the demo's to spend");
    assert(g.s.overlayMenuOpen, "a menu on a page not shown stays open");
    g.s.page = overlaysPageIndex;
    drive(g, [Event(FocusEvent(focused: false))], 96, 24);
    assert(!g.s.overlayMenuOpen && g.s.overlayMenuClosed == DismissReason.windowDeactivated,
        "on screen, it closes");
    g.s.page = pageIndexOf("dock");

    // Back on Overlays, the open menu waits for a paint before a press can
    // arm one of its items: the previous page is what is on screen.
    g.s.overlayMenuOpen = true;
    g.s.overlayMenuFresh = false;
    g.setPage(overlaysPageIndex);
    assert(g.s.overlayMenuFresh);
    // Focus lost before that paint: the menu was never on screen.
    g.onWindowFocus(FocusEvent(focused: false));
    assert(g.s.overlayMenuOpen, "a menu not yet painted is not dismissed");

    // A press in the content the window then loses never sees its release:
    // the shell's own dock lets go of it too, so the next drag on a divider
    // is the divider's.
    g.s.overlayMenuOpen = false;
    drive(g, [Event(PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: Point(60, 10)))], 96, 24);
    drive(g, [Event(FocusEvent(focused: false))], 96, 24);
    assert(g.dock.dividers.length, "precondition: the shell has a divider");
    const seam = g.dock.dividers[0].rect;
    drive(g, [Event(PointerEvent(action: PointerAction.press, button: PointerButton.left,
        pos: seam.origin))], 96, 24);
    assert(g.dock.resizing, "the divider takes the next press");
    drive(g, [Event(PointerEvent(action: PointerAction.release, button: PointerButton.left,
        pos: seam.origin))], 96, 24);
}

@("ui_gallery.gallery.componentsScrollbarsReachThePageThroughTheShell")
@safe unittest
{
    import pages.components_page : samplesKey;
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    // Page-local machines are useful only if the shell offers them the event.
    // Keep this at the full composition boundary: dock routing runs first,
    // then the Components page must still receive a press in its specimen.
    Gallery g;
    g.s.page = pageIndexOf("components");

    RecordingHost h;
    h.size = sizeOf(120, 70);
    auto tree = g.view(h);
    const bar = rectOf(tree,
        layout(tree, Constraints(maxW: 120, maxH: 70)), g.s.hitOf(samplesKey));
    assert(!bar.empty && bar.y < 70, "the specimen is visible in the frame");

    drive(g, [Event(PointerEvent(action: PointerAction.press,
        button: PointerButton.left,
        pos: Point(bar.x, bar.y + bar.height - 1)))], 120, 70);
    assert(g.s.componentBars[0].v.offset > 0,
        "the shell delivered the press to the Components page");
    assert(g.s.componentBars[0].v.dragging);

    drive(g, [Event(PointerEvent(action: PointerAction.release,
        button: PointerButton.left,
        pos: Point(bar.x, bar.y + bar.height - 1)))], 120, 70);
    assert(!g.s.componentBars[0].v.dragging && g.s.capture.isFree);
}

@("ui_gallery.gallery.aScrollbarGrabDoesNotAlsoPressWhatItPassesOver")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    // A grab owns the pointer. Dragging the bar across the page list must not
    // arm a nav row — the failure every hand-wired bar has, where letting go
    // over the sidebar navigates somewhere.
    Gallery g;
    g.s.page = pageIndexOf("slots");

    RecordingHost h;
    h.size = sizeOf(96, 24);
    auto tree = g.view(h);
    const bar = rectOf(tree, layout(tree, Constraints(maxW: 96, maxH: 24)),
        g.s.hitOf(contentBarKey));

    const page = g.s.page;
    drive(g, [
        Event(PointerEvent(action: PointerAction.press,
            button: PointerButton.left, pos: Point(bar.x, bar.y + 4))),
        Event(PointerEvent(action: PointerAction.drag,
            button: PointerButton.left, pos: Point(3, 2))),
        Event(PointerEvent(action: PointerAction.release,
            button: PointerButton.left, pos: Point(3, 2))),
    ], 96, 24);

    assert(g.s.page == page, "the drag did not activate a nav row");
    assert(g.s.press.activated == 0);
}

@("ui_gallery.gallery.hoveringTheBarWidensItOverSeveralFrames")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    // The second half of the report: no animation. The width is eased, so the
    // bar takes several frames to widen — and the frames it needs are the ones
    // it asks for, or the transition would stall wherever the pointer stopped.
    Gallery g;
    g.s.page = pageIndexOf("slots");

    RecordingHost h;
    h.size = sizeOf(96, 24);
    auto tree = g.view(h);
    const bar = rectOf(tree, layout(tree, Constraints(maxW: 96, maxH: 24)),
        g.s.hitOf(contentBarKey));
    const narrow = g.dock.scrollOf(Gallery.paneContent).vAnim.percent;

    auto rec = drive(g, [Event(PointerEvent(action: PointerAction.move,
        pos: Point(bar.x, bar.y + 3)))], 96, 24);

    assert(g.dock.scrollOf(Gallery.paneContent).v.hovered,
        "the bar knows the pointer is on it");
    assert(g.dock.scrollOf(Gallery.paneContent).vAnim.percent > narrow,
        "and it is widening");
    assert(rec.frames.length > 2,
        "the run kept framing until the ease finished");
    assert(!rec.frames[$ - 1].requested, "…and then stopped");
}

@("ui_gallery.gallery.theRegionDecidesTheORDEROfRefusal")
@safe unittest
{
    import registry : pageIndexOf;

    // This test used to assert the opposite — that a page owns its keys ONLY
    // while the keyboard is in it — and that rule was reported as a bug,
    // correctly: the status bar lists a page's keys in both regions, so a
    // reader on the page list pressed an advertised key and nothing happened.
    // The region now decides the ORDER of refusal, not whether the page is
    // asked at all. Its original guard is kept below, because that part was
    // right: a page must not take the list's own keys.
    Gallery g;
    g.s.page = pageIndexOf("layout");
    g.s.region = Region.nav;

    drive(g, [charEvent('w')]);
    assert(g.s.layoutDemo.widthMode == 1,
        "a key the shell does not claim reaches the page from the list");

    drive(g, [keyEvent(Key.tab), charEvent('w')]);
    assert(g.s.region == Region.content);
    assert(g.s.layoutDemo.widthMode == 2, "…and from the page itself");

    // The guard: `j`/`k` walk the page list even on a page that binds them,
    // because in the nav region the shell is asked first.
    g.s.region = Region.nav;
    const was = g.s.page;
    drive(g, [charEvent('j')]);
    assert(g.s.page != was, "the shell keeps its own keys in the list");
}

@("ui_gallery.gallery.anIdleCatalogAsksForNoTimedWake")
@safe unittest
{
    import core.time : Duration;
    import registry : pages, terminalPageIndex;

    // `UGL-O9`: the wake is the Terminal page's bill, not the catalog's. This
    // used to be a startup-fixed `idleTimeoutMs` in `RunConfig` — every page
    // woken twenty times a second so that one page's shell could speak — and
    // the ask being per frame is what confines it. A frame that asks for
    // nothing lets a terminal park on input alone.
    Gallery g;
    auto rec = drive(g, [keyEvent(Key.right), keyEvent(Key.right),
        charEvent('j')]);
    foreach (i, ref f; rec.frames)
        assert(f.wakeAsk == Duration.max,
            "a catalog with no terminal asked for a timed wake");

    // Including on the Terminal page itself while it holds no pane — and
    // including after `n`, which raises the spawn request but cannot fork a
    // shell here (`UGL20`), so no pane appears to owe a poll.
    Gallery t;
    t.s.page = terminalPageIndex;
    t.s.region = Region.content;
    auto rt = drive(t, [charEvent('n')]);
    assert(t.s.terms.count == 0, "no pty in a test");
    foreach (ref f; rt.frames)
        assert(f.wakeAsk == Duration.max,
            "an empty Terminal page asked for a timed wake");
}

@("ui_gallery.gallery.aFocusedTerminalOwnsTheKeyboard")
@safe unittest
{
    import registry : terminalPageIndex;

    // With a terminal focused, `q` must not quit, `Tab` must not move the
    // region, and `[` must not change the theme — they are the shell's keys
    // now. The run itself proves the first: a quit would end the script
    // early and record fewer frames.
    Gallery g;
    g.s.page = terminalPageIndex;
    g.s.region = Region.content;
    cast(void) g.s.terms.spawn(); // the model only — no pty in a test
    g.s.terms.focused = true;
    const theme = g.s.themeIndex;

    auto rec = drive(g, [charEvent('q'), keyEvent(Key.tab), charEvent('[')]);
    assert(!rec.quitRequested, "no key reached the shell's quit");
    assert(g.s.region == Region.content, "Tab went to the pty, not the shell");
    assert(g.s.themeIndex == theme);
    assert(g.s.terms.focused, "only the chord releases the capture");
}

@("ui_gallery.gallery.theChordAlwaysReturnsTheKeyboard")
@safe unittest
{
    import registry : terminalPageIndex;
    import sparkles.input : Mods;

    Gallery g;
    g.s.page = terminalPageIndex;
    g.s.region = Region.content;
    cast(void) g.s.terms.spawn();
    g.s.terms.focused = true;

    drive(g, [charEvent(']', Mods(ctrl: true))]);
    assert(!g.s.terms.focused, "Ctrl+] is never the shell's to keep");

    // And the shell is really back: the next `q` ends the run first thing.
    g.s.terms.focused = true;
    auto rec = drive(g, [charEvent('`', Mods(ctrl: true)), charEvent('q')]);
    assert(!g.s.terms.focused);
    assert(rec.quitRequested, "the q after the chord reached the shell");
}

@("ui_gallery.gallery.theOverlayListsTheNavFallback")
@safe unittest
{
    import registry : pageIndexOf;

    // From the page list, the overlay must list exactly the page keys the
    // fallback makes live — and none the shell would take first, or the
    // overlay advertises a key that does something else.
    Gallery g;
    g.s.page = pageIndexOf("components");
    assert(g.s.region == Region.nav);

    bool sawLive, sawArrow, sawRange;
    foreach (ref bnd; g.navFallbackRows())
    {
        sawLive |= bnd.cmd == GalleryCommand.compScrollDown; // 'n' — unclaimed
        sawArrow |= bnd.cmd == GalleryCommand.compTabNext;   // → is the shell's
        sawRange |= bnd.cmd == GalleryCommand.compAction;    // 1-4 inside 1-9
    }
    assert(sawLive, "an unclaimed page key is listed — it fires from here");
    assert(!sawArrow, "a shell-claimed arrow is not — the shell takes it");
    assert(!sawRange, "…nor a range the shell's own range covers");

    // In the content region the main listing already carries the page's
    // rows, so the fallback cut is empty rather than a duplicate.
    g.s.region = Region.content;
    assert(g.navFallbackRows().length == 0);
}

@("ui_gallery.gallery.captureReleaseChordSpellings")
@safe pure nothrow @nogc unittest
{
    import sparkles.input : Mods;
    import sparkles.ui.focus : checkGrab, GrabVerdict, KeyGrab;
    import keymap : normaliseGrabKey, terminalGrabPolicy;

    // Every spelling an input layer might deliver releases the grab; text
    // and the shell's own interrupt stay the pty's.
    static bool releases(in KeyEvent k) @safe pure nothrow @nogc
    {
        KeyGrab g;
        g.take(1);
        return checkGrab(g, normaliseGrabKey(k), terminalGrabPolicy)
            == GrabVerdict.released;
    }

    assert(releases(KeyEvent(Key.char_, ']', Mods(ctrl: true))));
    assert(releases(KeyEvent(Key.char_, '`', Mods(ctrl: true))));
    assert(releases(KeyEvent(Key.char_, '\x1d')));
    assert(!releases(KeyEvent(Key.char_, ']')), "a bare ] is text");
    assert(!releases(KeyEvent(Key.char_, 'c', Mods(ctrl: true))),
        "Ctrl+C is the shell's interrupt, never the gallery's");
}

@("ui_gallery.gallery.terminalTabHoverRevealsTheClose")
@safe unittest
{
    import pages.terminal_page : closeHit, tabHit;
    import registry : terminalPageIndex;
    import sparkles.input : PointerAction, PointerEvent;
    import sparkles.ui.state : hoverTargets;

    // The ✕ is hover-revealed: absent from a cold tree, present (with the
    // close lane's hit id) once the pointer rests on the tab's row — driven
    // through the real event path, not by poking the hover state.
    Gallery g;
    g.s.page = terminalPageIndex;
    g.s.surface = sizeOf(100, 30);
    const id = g.s.terms.spawn();

    // Find the tab row's painted rect the way the shell does.
    RecordingHost h;
    h.size = sizeOf(100, 30);
    auto tree = g.view(h);
    auto frames = layout(tree,
        Constraints(maxW: g.s.surface.width, maxH: g.s.surface.height));
    const targets = hoverTargets(tree, frames);
    Point at;
    bool found;
    foreach (t; targets)
        if (t.hitId == tabHit(g.s, id))
        {
            at = Point(t.rect.x + 1, t.rect.y);
            found = true;
        }
    assert(found, "the tab row must be hit-testable");

    bool hasClose()
    {
        auto b2 = Builder();
        auto t2 = b2.finish(pages[g.s.page].view(b2, g.s));
        foreach (ref n; b2.nodes)
            if (n.kind == WidgetKind.text && n.text == "✕"
                && n.hitId == closeHit(g.s, id))
                return true;
        cast(void) t2;
        return false;
    }

    assert(!hasClose, "no pointer, no close button");
    drive(g, [Event(PointerEvent(action: PointerAction.move, pos: at))],
        100, 30);
    assert(g.s.hover.isHot(tabHit(g.s, id)));
    assert(hasClose, "a hovered row reveals its ✕");
}

@("ui_gallery.gallery.tabIsNeverThePagesToTake")
@safe unittest
{
    import registry : pageIndexOf;

    // Whatever a page claims, Tab gets a reader back out. A page that could
    // capture it could strand them inside itself with no keyboard route home.
    Gallery g;
    g.s.page = pageIndexOf("tree");
    g.s.region = Region.content;
    drive(g, [keyEvent(Key.tab)]);
    assert(g.s.region == Region.nav);
}

@("ui_gallery.gallery.aSplitDragIsOwnedByThePress")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    // Press the divider, then drag well past the pane beside it. The capture
    // keeps every subsequent move, so the divider follows the pointer instead
    // of letting go the moment the pointer is over something else.
    Gallery g;
    g.s.page = pageIndexOf("split");
    const before = g.s.split.size;

    RecordingHost h;
    h.size = sizeOf(96, 30);
    auto tree = g.view(h);
    const targets = hoverTargets(tree, layout(tree, Constraints(maxW: 96, maxH: 30)));

    Point grab;
    bool found;
    foreach (t; targets)
        if (t.hitId && t.hitId == g.s.hitOf(dividerKey))
        {
            grab = Point(t.rect.x, t.rect.y + 1);
            found = true;
            break;
        }
    assert(found, "the divider is not hit-testable");

    drive(g, [
        Event(PointerEvent(action: PointerAction.press, pos: grab)),
        Event(PointerEvent(action: PointerAction.drag,
            pos: Point(grab.x + 6, grab.y))),
    ], 96, 30);

    assert(g.s.split.size == before + 6, "the pane followed the delta");
    assert(g.s.split.dragging, "and the grab is still in flight");

    drive(g, [Event(PointerEvent(action: PointerAction.release,
        pos: Point(grab.x + 6, grab.y)))], 96, 30);
    assert(!g.s.split.dragging);
    assert(g.s.split.size == before + 6, "the size survives the release");
}

@("ui_gallery.gallery.everyStampedIdIsIssuedByTheRegistry")
@safe unittest
{
    import sparkles.ui.hit_ids : HitKey, HitRegistry;

    // INP27 over real frames: on every page, with the inspector open, each id
    // the shell, the page and the inspector stamp is one the registry issued
    // this frame — no hand-picked constant survives — and the shell's nav rows
    // and the inspector's rows never share an id with the page's blocks.
    foreach (i, ref p; pages)
    {
        Gallery g;
        g.s.page = i;
        g.s.inspectorOpen = true;
        g.s.surface = sizeOf(160, 40);
        cast(void) g.s.terms.spawn();
        RecordingHost h;
        h.size = sizeOf(160, 40);
        auto tree = g.view(h);
        assert(g.s.inspectorVisible, "the frame shows the inspector");
        size_t stamped;
        foreach (ref n; tree.nodes)
        {
            if (!n.hitId)
                continue;
            HitKey key;
            size_t index;
            assert(g.s.hits.ownerOf(n.hitId, key, index),
                "page " ~ p.title ~ " stamps an id no key holds");
            ++stamped;
        }
        assert(stamped >= pages.length, "the nav rows at least are hit-testable");
        const nav = g.s.hits.find(navKey);
        assert(nav.length == pages.length);
        foreach (ref n; tree.nodes)
            if (n.hitId && !nav.contains(n.hitId))
                assert(n.hitId < nav.base || n.hitId >= nav.base + HitRegistry.stride);
    }
}

@("ui_gallery.gallery.clickingAThemeRowSelectsIt")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    // A page claims hit ids under its own key and the shell routes them back —
    // the seam that lets a page be interactive without the shell knowing what
    // it is showing. The click point comes from the target the painter used,
    // so this cannot pass by clicking somewhere the row is not drawn.
    Gallery g;
    g.s.page = pageIndexOf("themes");
    g.s.themeIndex = 10;

    RecordingHost h;
    h.size = sizeOf(96, 30);
    auto tree = g.view(h);
    const targets = hoverTargets(tree, layout(tree, Constraints(maxW: 96, maxH: 30)));

    // The row for whichever theme the list happens to be showing first.
    size_t wanted = size_t.max;
    Point at;
    foreach (t; targets)
    {
        const which = themeAt(g.s, t.hitId);
        if (which != size_t.max && which != g.s.themeIndex)
        {
            wanted = which;
            at = Point(t.rect.x + 1, t.rect.y);
            break;
        }
    }
    assert(wanted != size_t.max, "no theme row is hit-testable");

    drive(g, [
        Event(PointerEvent(action: PointerAction.press, pos: at)),
        Event(PointerEvent(action: PointerAction.release, pos: at)),
    ], 96, 30);
    assert(g.s.themeIndex == wanted);
}

@("ui_gallery.gallery.noPageOverflowsTheSurfaceSideways")
@safe unittest
{
    import registry : pages;
    import sparkles.ui.geometry : Constraints;
    import sparkles.ui.widget : Visibility;

    // The shell-level twin of the catalog sweep's own width check — which
    // measures a page against the pane it is *told* it has. This measures the
    // assembled frame, and so catches the case the first one cannot: a pane
    // whose advertised width did not account for the chrome beside it.
    //
    // The invariant is "nothing overflows unless it is deliberately clipped".
    // A node under a `clipX` ancestor is allowed past the edge — that is what
    // clipping is for, and the display list culls it — so the walk carries the
    // clip state down rather than testing every frame blindly.
    static immutable int[2][] surfaces = [[80, 24], [120, 40], [46, 12]];
    foreach (i, ref p; pages)
        foreach (ref wh; surfaces)
        {
            Gallery g;
            RecordingHost h;
            h.size = sizeOf(wh[0], wh[1]);
            g.s.page = i;
            auto tree = g.view(h);
            auto frames = layout(tree, Constraints(maxW: wh[0], maxH: wh[1]));

            void walk(uint n, bool clipped)
            {
                const node = tree.nodes[n];
                if (node.visibility == Visibility.collapsed)
                    return;
                if (!clipped)
                    assert(frames[n].rect.right <= wh[0],
                        p.title ~ " overflows the surface sideways");
                foreach (c; node.children)
                    walk(c, clipped || node.clipX);
            }

            walk(tree.root, false);
        }
}

@("ui_gallery.gallery.aReleaseOverADifferentRowActivatesNothing")
@safe unittest
{
    // Press on one row, release on another: `PressState` refuses it, so the
    // page must not change. The classic `if (clicked && inRect)` bug.
    Gallery g;
    const page = g.s.page;
    drive(g, [
        Event(PointerEvent(action: PointerAction.press, pos: Point(3, 1))),
        Event(PointerEvent(action: PointerAction.release, pos: Point(3, 20))),
    ]);
    assert(g.s.page == page);
}

@("ui_gallery.gallery.survivesAHostileSurface")
@safe unittest
{
    // A terminal smaller than the chrome must still produce a frame rather than
    // handing the layout engine a negative extent.
    Gallery g;
    auto rec = drive(g, [keyEvent(Key.down), charEvent(']')], 20, 4);
    assert(rec.drawnFrames >= 3);
    foreach (ref f; rec.frames)
        assert(f.ops.length > 0);
}

@("ui_gallery.gallery.theToastAnimatesToItsEndAndThenStops")
@safe unittest
{
    // The recording host has a frame clock, so the notice is timed: it asks for
    // one more frame at a time and the run keeps going until it stops asking.
    // The property under test is that it DOES stop — a `requestFrame` that
    // never retires is a busy loop on the GPU target.
    Gallery g;
    auto rec = drive(g, [charEvent(']')]);

    assert(rec.frames.length > 3, "the notice animated past the script");
    assert(!rec.frames[$ - 1].requested, "and stopped asking");
    assert(!g.s.toast.visible);
}

@("ui_gallery.gallery.withoutAFrameClockTheToastWaitsForAnEvent")
@safe unittest
{
    // A terminal reports no frame time, so a timed hold would never elapse and
    // the notice would stay up forever. It holds until the next event instead —
    // the machine's own mode for a target with no clock.
    Gallery g;
    auto rec = runAppRecorded(g, RunConfig.init, [charEvent(']'), charEvent('j')],
        (ref RecordingHost h) { h.frameSeconds = 0; });

    assert(!g.s.hasFrameClock);
    assert(!g.s.toast.visible, "the following event dismissed it");
    // No frame was ever requested, so a terminal blocking on input stays
    // blocked rather than being woken by an animation it cannot run.
    foreach (ref f; rec.frames)
        assert(!f.requested);
}

@("ui_gallery.gallery.resizeReachesTheState")
@safe unittest
{
    // `HST7`: the producer's zero-size resize is filled in by the host, so the
    // shell never has to know that a terminal's resize signal carries no size.
    Gallery g;
    drive(g, [Event(ResizeEvent())], 132, 50);
    assert(g.s.surface == sizeOf(132, 50));
}

@("ui_gallery.gallery.aKeyReleaseIsNotASecondPress")
@safe unittest
{
    // A window reports releases; a terminal does not. An app switching on the
    // key alone would act twice per stroke on one target and once on the other.
    Gallery g;
    auto down = KeyEvent(Key.char_, ']');
    auto up = down;
    up.action = KeyAction.release;
    drive(g, [Event(down), Event(up)]);
    assert(g.s.themeIndex == 8, "the release did not cycle a second theme");
}

@("ui_gallery.gallery.profileSwitchStaysBelowItsCeiling")
@safe unittest
{
    import sparkles.ui.tokens : capabilitiesOf, meet, Profile;

    // Started at `--profile enhanced`: `}` reaches baseline and stops there,
    // `{` comes back to enhanced and stops there — never wider than the
    // terminal it was started as.
    Gallery g = Gallery(GalleryState(profileCeiling: ProfileChoice.enhanced,
        profile: ProfileChoice.enhanced));
    auto rec = drive(g, [charEvent('}')]);
    assert(g.s.profile == ProfileChoice.baseline);
    assert(rec.target == meet(rec.declaredTarget, capabilitiesOf(Profile.baseline)),
        "the host paints the frame for the narrowed target");
    drive(g, [charEvent('}')]);
    assert(g.s.profile == ProfileChoice.baseline, "baseline is the floor");
    drive(g, [charEvent('{'), charEvent('{')]);
    assert(g.s.profile == ProfileChoice.enhanced, "the ceiling is the roof");
}

@("ui_gallery.gallery.nativeIsTheDefaultAndWidensTheHost")
@safe unittest
{
    // No `--profile`: the host paints what it declares, and the switch can
    // step down through every profile and back to it.
    Gallery g;
    auto rec = drive(g, [charEvent('}')]);
    assert(g.s.profile == ProfileChoice.full);
    rec = drive(g, [charEvent('{')]);
    assert(g.s.profile == ProfileChoice.native);
    assert(rec.target == rec.declaredTarget, "native is no narrowing at all");
}

@("ui_gallery.gallery.emulatorBoundsTheProfileSwitch")
@safe unittest
{
    import sparkles.ui.emulators : presetOf = capabilitiesOf, Emulator;
    import sparkles.ui.tokens : capabilitiesOf, meet, Profile;

    // `--emulator kitty`: the host paints for what kitty answered, the switch
    // steps the profile inside it, and stepping back to `native` keeps the
    // preset — it is fixed for the run, not one more rung.
    const kitty = presetOf(Emulator.kitty);
    Gallery g = Gallery(GalleryState(emulator: EmulatorChoice.kitty));
    auto rec = drive(g, Event[].init);
    assert(rec.target == meet(rec.declaredTarget, kitty));
    rec = drive(g, [charEvent('}'), charEvent('}')]);
    assert(g.s.profile == ProfileChoice.enhanced);
    assert(rec.target == meet(rec.declaredTarget,
        meet(capabilitiesOf(Profile.enhanced), kitty)));
    rec = drive(g, [charEvent('{'), charEvent('{')]);
    assert(g.s.profile == ProfileChoice.native);
    assert(rec.target == meet(rec.declaredTarget, kitty), "native is the preset alone");
}

@("ui_gallery.gallery.themeFollowsTheColorScheme")
@safe unittest
{
    import sparkles.input : ColorSchemeEvent;

    // `INP22`: a dark theme on a surface that goes light becomes its light
    // sibling, and back.
    Gallery g;
    foreach (i, n; themeNames)
        if (n == "github-dark")
            g.s.themeIndex = i;
    drive(g, [Event(ColorSchemeEvent(dark: false))]);
    assert(g.s.themeName == "github-light");
    drive(g, [Event(ColorSchemeEvent(dark: true))]);
    assert(g.s.themeName == "github-dark");

    // Already matching: nothing changes, and nothing is announced.
    drive(g, [Event(ColorSchemeEvent(dark: true))]);
    assert(g.s.themeName == "github-dark");

    // The default has no light sibling: it stays, and the toast says why.
    Gallery d;
    drive(d, [Event(ColorSchemeEvent(dark: false))]);
    assert(d.s.themeName == "tokyo-night");
    assert(d.s.toastText == "tokyo-night has no light sibling");
}

@("ui_gallery.gallery.propertyFilterUsesTheWindowClipboard")
@safe unittest
{
    import sparkles.input : pasteChunks;
    import sparkles.ui.editor.keys : windowCommandMods;
    import sparkles.ui_app.backend : Backend;

    // `EDY5`: in a window, Ctrl-V (Cmd-V on macOS) in the Property filter
    // asks the host to read; the paste that answers it becomes the query.
    Gallery g;
    RecordingHost h;
    h.backend = Backend.gui;
    h.capabilities.clipboardRead = true;
    h.size = sizeOf(80, 24);
    g.s.page = propertyPageIndex;
    g.s.prop.ensure();
    g.s.prop.tv.filterStart();
    g.handle(h, charEvent('v', windowCommandMods));
    assert(h.clipboardReads.length == 1);
    pasteChunks("theme", (Event ev) { g.handle(h, ev); }, h.clipboardReads[0]);
    assert(g.s.prop.tv.filterQuery == "theme");
}

@("ui_gallery.gallery.propertyFilterShowsComposition")
@safe unittest
{
    import sparkles.ui_app.record : recordedText;

    // `EDI2`, `EDI3`: a composition reaches the typed-into filter; the commit
    // arrives as typed text and becomes the query.
    Gallery g;
    RecordingHost h;
    h.holdTexts(["て"]);
    g.s.page = propertyPageIndex;
    g.s.prop.ensure();
    g.s.prop.tv.filterStart();
    CompositionEvent update;
    update.preedit = recordedText(0);
    update.cursor = 3;
    g.handle(h, Event(update));
    assert(g.s.prop.tv.filter.state.composition.active);
    assert(g.s.prop.tv.filterQuery == "", "a preedit is not the query");
    g.handle(h, charEvent('テ'));
    assert(g.s.prop.tv.filterQuery == "テ" && !g.s.prop.tv.filter.state.composition.active);
}

/// `INP31`: the shell's pointer shapes, hovered and pressed through the
/// event vocabulary, as the host receives them — a nav row activates, a bar
/// scrolls, a held press keeps its element's shape off the element, the
/// frame after release is the element under the pointer's and after leave
/// `default`.
@("ui_gallery.gallery.pointerShapesFollowTheTable")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.ui.geometry : Constraints;

    Gallery g;
    g.s.page = pageIndexOf("slots");
    RecordingHost h;
    h.size = sizeOf(96, 24);
    auto tree = g.view(h);
    auto frames = layout(tree, Constraints(maxW: 96, maxH: 24));
    const nav = rectOf(tree, frames, g.s.hitOf(navKey, 1));
    const bar = rectOf(tree, frames, g.s.hitOf(contentBarKey));
    assert(!nav.empty && !bar.empty);
    const onNav = Point(nav.x + 1, nav.y);
    const onBar = Point(bar.x, bar.y + 2);

    PointerShape after(PointerAction a, Point at)
    {
        const button = a == PointerAction.press || a == PointerAction.release
            ? PointerButton.left : PointerButton.none;
        auto rec = drive(g, [Event(PointerEvent(action: a, button: button, pos: at))], 96, 24);
        assert(rec.shapes.length, "every pointer event writes a shape");
        return rec.shapes[$ - 1];
    }

    assert(after(PointerAction.move, onNav) == PointerShape.pointer, "a nav row activates");
    assert(after(PointerAction.move, onBar) == PointerShape.nsResize, "a bar scrolls");
    assert(after(PointerAction.move, onNav) == PointerShape.pointer);
    assert(after(PointerAction.press, onNav) == PointerShape.pointer);
    assert(after(PointerAction.drag, onBar) == PointerShape.pointer,
        "held, the press decides over whatever the pointer crosses");
    assert(after(PointerAction.release, onBar) == PointerShape.nsResize,
        "released, the element under the pointer does");
    assert(after(PointerAction.leave, onBar) == PointerShape.default_, "and after leave, nothing");

    Gallery split;
    split.s.page = pageIndexOf("split");
    auto splitTree = split.view(h);
    const divider = rectOf(splitTree, layout(splitTree, Constraints(maxW: 96, maxH: 24)),
        split.s.hitOf(dividerKey));
    assert(!divider.empty);
    auto rec = drive(split, [Event(PointerEvent(action: PointerAction.move,
        pos: Point(divider.x, divider.y + 1)))], 96, 24);
    assert(rec.shapes[$ - 1] == PointerShape.ewResize, "the divider moves across");

    Gallery text;
    text.s.page = pageIndexOf("text");
    // Tall enough that the note is on screen, not below the fold.
    RecordingHost tall;
    tall.size = sizeOf(96, 120);
    auto textTree = text.view(tall);
    const note = rectOf(textTree, layout(textTree, Constraints(maxW: 96, maxH: 120)),
        text.s.hitOf(noteKey));
    assert(!note.empty && note.bottom <= 120);
    rec = drive(text, [Event(PointerEvent(action: PointerAction.move,
        pos: Point(note.x + 1, note.y)))], 96, 120);
    assert(rec.shapes[$ - 1] == PointerShape.text, "the note is text");
}

/// `SCV14`: on a target that paints between rows a wheel notch over the page
/// glides — mid-way the content and its thumb are a fraction past the offset
/// — and comes to rest on a whole row; a terminal steps the same notch at once.
@("ui_gallery.gallery.theWheelGlidesWhereFractionsShow")
@safe unittest
{
    import registry : pageIndexOf;
    import sparkles.input.capability : mousePointer;
    import sparkles.ui.components.chrome : vBar;

    // A window's target: the recording host, painting between rows.
    static struct PixelHost
    {
        RecordingHost rec;
        alias rec this;
        TargetCapabilities target() const @safe pure nothrow @nogc
        {
            TargetCapabilities t = rec.target;
            t.subCellScroll = true;
            return t;
        }
    }

    Gallery g;
    g.s.page = pageIndexOf("slots");
    PixelHost h;
    h.size = sizeOf(96, 24);
    h.capabilities = mousePointer;
    cast(void) g.view(h);
    g.handle(h, Event(WheelEvent(dy: 3, pos: Point(40, 10))));
    cast(void) g.dock.tickScroll(0.05f, mousePointer);
    assert(g.dock.fracV(Gallery.paneContent) > 0, "mid-glide, between rows");
    assert(vBar(g.dock.scrollOf(Gallery.paneContent),
        g.dock.offsetV(Gallery.paneContent)).offsetFrac > 0, "the thumb too");
    foreach (_; 0 .. 60)
        cast(void) g.dock.tickScroll(1.0f / 60, mousePointer);
    assert(g.dock.offsetV(Gallery.paneContent) == 3
        && g.dock.fracV(Gallery.paneContent) == 0, "it rests on a row");

    Gallery cells;
    cells.s.page = pageIndexOf("slots");
    RecordingHost t;
    t.size = sizeOf(96, 24);
    cast(void) cells.view(t);
    cells.handle(t, Event(WheelEvent(dy: 3, pos: Point(40, 10))));
    assert(cells.dock.offsetV(Gallery.paneContent) == 3
        && cells.dock.fracV(Gallery.paneContent) == 0, "a terminal steps at once");
}
