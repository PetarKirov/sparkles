/**
The terminal as a desktop window: the workspace's tabs and splits filling
it, every key routed through the terminal's binding table first (`TKM1`–
`TKM5`), the key guide over the bottom.

The panes' own chords are off (`TerminalViewOptions.builtinChords`): copy,
paste and the font size are table rows here, so they appear in the key guide
and a user can rebind them. A key the table does not claim goes to the
focused pane's program unchanged.
*/
module desktop_terminal;

import core.time : Duration, msecs, seconds;

import sparkles.base.term_color : RgbColor;
import sparkles.input : Event, KeyEvent, match;
import sparkles.ui.geometry : Rect;
import sparkles.ui.layout : Frame;
import sparkles.ui.widget : WidgetTree;
import sparkles.ui_app.backend : Backend;

import chrome : ChromeTheme;
import desktop_integration : DesktopIntegration;
import key_router : KeyRouter, paintGuide, Route;
import settings_load : LoadedConfig;
static import settings_page;
import settings_store : TerminalSettingsStore;
import sparkles.rex : RexLoop;
import keymap : KeyCommand, TermCommand, TermContext;
import selection_menu : SelectionUi;
import workspace_host : WorkspaceHost;

// The native host keeps what the panes and the chrome paint through: a drift
// fails this build, not the window at run time (`UVX11`).
version (TerminalVulkan)
{
    import sparkles.terminal_view.component : hasPixelCanvas, reportsCellPixels;
    import sparkles.ui_app.native_loop : NativeHost;
    import sparkles.ui.geometry : Size;

    static assert(hasPixelCanvas!NativeHost && reportsCellPixels!NativeHost
        && __traits(compiles, (ref NativeHost h) { Size s = h.pixels; }),
        "the native host no longer offers what the terminal paints through");
}

/// The whole-window desktop component.
struct DesktopTerminal
{
    WorkspaceHost host;
    KeyRouter keys;
    /// The session bus: the system scheme and notifications (D43).
    DesktopIntegration desktop;
    /// The right-click menu over the selection (`TSE7`).
    SelectionUi selection;
    /// The chrome's colours: the terminal scheme's foreground and background
    /// (D17).
    RgbColor chromeFg = RgbColor(0xcd, 0xd6, 0xf4);
    /// ditto
    RgbColor chromeBg = RgbColor(0x1e, 0x1e, 0x2e);
    /// The divider and focus-mark colours.
    RgbColor divider = RgbColor(0x45, 0x47, 0x5a);
    /// ditto
    RgbColor accent = RgbColor(0x89, 0xb4, 0xfa);
    /// Where the workspace is saved (`TSS14`); empty: not saved.
    string statePath;
    /// The configuration in effect; the settings page edits it (`TSP2`).
    LoadedConfig config;

    private int defaultFontPx;
    private bool guideWasShown;
    /// A paste's chunks so far, while a modal surface takes it.
    private char[] surfacePaste;
    private TerminalSettingsStore* settings; // the open page's
    private settings_page.SettingsPage settingsPage; // the last one opened
    private int startFontPt; // the font size the window opened at
    private bool fontPending; // the page changed the font size

    private bool windowFocused = true; // last frame's, for the save on leaving

    /// The launch's once-only effects (log, bus, openers, shells), which
    /// `launchDesktop` owns; null: none.
    bool delegate(Backend arm) @system prepareSession;

    @disable this(this);

    /// The prepare phase (`HST21`): after the glibc decision, before the
    /// window opens. `false` stops the run, the session having said why.
    bool prepare(Backend arm) @system => prepareSession is null || prepareSession(arm);

    /// Every pane's GPU resources belong to this live host session; the
    /// workspace is saved before they go.
    void shutdown(H)(ref H h) @system
    {
        save();
        host.stopRexCatalogs();
        if (host.rex !is null)
            host.rex.stop();
        host.pool.closeAll();
        // The servers learn that the client left, and do not wait for it.
        cast(void) RexLoop.finish(1.seconds);
    }

    /// Advances the guide's clock, then every pane's frame.
    WidgetTree view(H)(ref H h)
    {
        import chrome : windowPixels;

        const screen = windowPixels(h);
        const screenW = screen.width, screenH = screen.height;

        if (defaultFontPx == 0)
        {
            defaultFontPx = h.fontSizePx;
            startFontPt = config.effective.appearance.font.size;
        }
        if (fontPending && startFontPt > 0)
        {
            fontPending = false;
            h.fontSize(defaultFontPx * config.effective.appearance.font.size / startFontPt);
        }
        keys.unseenNotifications = host.notifications.unseen; // `TPG11`
        keys.tick((cast(long)(h.frameSeconds * 1000)).msecs);
        const wait = keys.untilShown;
        if (wait != Duration.max)
            static if (__traits(compiles, h.wakeIn(wait)))
                h.wakeIn(wait);
        noteGuide();

        if (desktop.tick(host))
        {
            followColors();
            host.setViewerColors(chromeFg, chromeBg); // `TDV7`
        }
        host.theme = ChromeTheme.of(chromeFg, chromeBg);
        selection.frame(h, host);
        host.frame(h, Rect(0, 0, screenW, screenH));
        if (host.takeDirty())
            save();
        // Leaving the foreground saves too (`TSS14`): a phone may kill the app
        // there without a shutdown, and the directories the shells moved to
        // (`refreshCwds`) mark nothing dirty.
        version (TerminalVulkan) {}
        else
        {
            import raylib : IsWindowFocused;

            const focusedNow = IsWindowFocused();
            if (windowFocused && !focusedNow)
                save();
            windowFocused = focusedNow;
        }
        // The last pane closed: the window goes with it (`TSS5`).
        if (host.ws.empty)
            h.quit();
        return WidgetTree.init;
    }

    /// Keys through the table; a paste to the focused pane.
    void handle(H)(ref H h, in Event e)
    {
        import sparkles.input : EndOfInput, FocusEvent, PasteEvent, PointerAction,
            PointerButton, PointerEvent, WheelEvent;

        e.match!(
            (in KeyEvent k) { onKey(h, k); },
            (in PasteEvent p) {
                // A modal surface with a field takes the whole paste, once its
                // last chunk is in (`EDI4`); nothing under it reaches a pane.
                if (host.surfaces.modal)
                {
                    surfacePaste ~= p.text[];
                    if (p.last)
                    {
                        cast(void) host.surfaces.paste(surfacePaste);
                        surfacePaste = null;
                    }
                    return;
                }
                if (auto tv = host.focusedView())
                    tv.onPaste(p);
            },
            (in WheelEvent w) {
                const surfaced = host.scrollSurface(w);
                const bannered = !surfaced && w.dy != 0
                    && host.scrollBanner(w.pos.x, w.pos.y, w.dy);
                // Only a wheel nothing above consumed reaches the panes.
                if (host.mousePointer && !surfaced && !bannered)
                    host.applyWheel(w);
            },
            (in PointerEvent p) {
                // The host's events are the mouse, for the chrome and the
                // panes alike, and a right press opens the selection menu.
                if (host.mousePointer)
                {
                    host.notePointer(p);
                    if (p.action == PointerAction.press && p.button == PointerButton.right)
                    {
                        selection.frame(h, host);
                        import chrome : windowPixels;

                        const screen = windowPixels(h);
                        cast(void) selection.rightClick(host,
                            Rect(0, 0, screen.width, screen.height),
                            host.cellWidth, host.cellHeight, p.pos, p.mods.shift);
                    }
                }
            },
            (in FocusEvent f) {
                if (!f.focused)
                    host.surfaces.cancelPointer();
                version (TerminalVulkan)
                {
                    if (windowFocused && !f.focused)
                        save();
                    windowFocused = f.focused;
                }
            },
            (in EndOfInput _) { h.quit(); },
            (in _) {},
        );
    }

    /// The panes, then the guide over the window's bottom rows.
    void paint(H)(ref H h, in WidgetTree, in Frame[])
    {
        // Surfaces lay out in the faces that draw them (`GLY10`).
        static if (__traits(hasMember, H, "textMeasure"))
        {
            import std.functional : toDelegate;
            import chrome : ChromeMeasure, useChromeMeasure;
            import sparkles.ui.style : TextStyle;

            static typeof(h.textMeasure()) gm;
            static int width(scope const(char)[] s, in TextStyle st) @safe => gm.width(s, st);
            static int rows(in TextStyle st) @safe => gm.rows(st);
            gm = h.textMeasure();
            useChromeMeasure(ChromeMeasure(toDelegate(&width), toDelegate(&rows)));
        }
        import chrome : windowPixels;

        const screen = windowPixels(h);
        const sw = screen.width, sh = screen.height;

        host.paint(h, Rect(0, 0, sw, sh), divider, accent);
        paintGuide(h, keys, context, h.size.width, h.size.height, 0, 0, chromeFg, chromeBg,
            sw, sh);
    }

    /// The chrome takes the scheme's foreground and background (D17).
    void followColors() @safe pure nothrow @nogc
    {
        const c = desktop.currentColors;
        if (c.hasForeground)
            chromeFg = c.foreground;
        if (c.hasBackground)
            chromeBg = c.background;
    }

    private TermContext context() const => TermContext(overlayOpen: host.surfaces.modal, promptOpen: host.promptOpen);

    private void onKey(H)(ref H h, in KeyEvent k)
    {
        // A surface with a search field types first; it declines the chords and
        // the keys the overlay rows answer (`TKM4`).
        if (host.surfaces.modal && host.surfaces.key(k))
        {
            noteGuide();
            return;
        }
        const r = keys.route(k, context);
        final switch (r.route)
        {
            case Route.program:
                // Under a surface nothing typed reaches a pane (`TKM4`).
                if (!host.surfaces.modal)
                    host.forward(h, k);
                else
                    cast(void) host.surfaces.key(k);
                break;
            case Route.consumed:
                break;
            case Route.execute:
                run(h, r.command);
                break;
        }
        noteGuide();
    }

    /// Runs one of the terminal's commands.
    private void run(H)(ref H h, KeyCommand c)
    {
        if (host.run(h, c, Rect(0, 0, h.size.width, h.size.height)))
            return;
        final switch (c.cmd)
        {
            case TermCommand.copy:
                if (auto tv = host.focusedView())
                    cast(void) tv.copy(h);
                break;
            case TermCommand.paste:
                if (auto tv = host.focusedView())
                    tv.pasteClipboard();
                break;
            case TermCommand.fontLarger:
                h.fontSize(h.fontSizePx + 2);
                break;
            case TermCommand.fontSmaller:
                if (h.fontSizePx > 6)
                    h.fontSize(h.fontSizePx - 2);
                break;
            case TermCommand.fontReset:
                if (defaultFontPx > 0)
                    h.fontSize(defaultFontPx);
                break;
            case TermCommand.none:
            case TermCommand.showGuide: // the guide consumes its own row
            case TermCommand.dismiss:
                host.surfaces.cancel();
                break;
            case TermCommand.confirm:
                host.surfaces.confirm();
                break;
            case TermCommand.toggleExtraKeys: // no extra-keys row here
                break;
            case TermCommand.openSettings:
                openSettings();
                break;
            // The workspace's own, answered above.
            case TermCommand.newTab, TermCommand.closeTab, TermCommand.nextTab,
                TermCommand.prevTab, TermCommand.goToTab, TermCommand.splitRight,
                TermCommand.splitDown, TermCommand.focusLeft, TermCommand.focusRight,
                TermCommand.focusUp, TermCommand.focusDown, TermCommand.resizeLeft,
                TermCommand.resizeRight, TermCommand.resizeUp, TermCommand.resizeDown,
                TermCommand.zoomPane,
                TermCommand.renameTab, TermCommand.renamePane, TermCommand.moveTabLeft, TermCommand.moveTabRight,
                TermCommand.movePaneLeft, TermCommand.movePaneRight, TermCommand.movePaneUp,
                TermCommand.movePaneDown, TermCommand.floatPane,
                TermCommand.closePane, TermCommand.promptRerun, TermCommand.promptShell,
                TermCommand.promptClose, TermCommand.tabTree, TermCommand.sessions, TermCommand.openAbout,
                TermCommand.openLogs, TermCommand.openNotifications, TermCommand.openActivity,
                TermCommand.showCredits:
                break;
        }
    }

    /// Opens the settings page as a modal panel (`TSP6`).
    private void openSettings() @system
    {
        import about_page : processBuild;
        import settings_page : SettingsPage;

        settings = new TerminalSettingsStore;
        *settings = TerminalSettingsStore.from(config);
        auto self = &this;
        auto page = new SettingsPage(settings, (uint mask) { self.applySettings(mask); });
        page.rexVersionText = processBuild.info.version_.length ? processBuild.info.version_ : "dev";
        page.rexDesk = host.rexDesk;
        settingsPage = page;
        host.surfaces.push(page);
    }

    private void syncRex() @system
    {
        import about_page : processBuild;
        import rex_setup : applySavedRexSession, makeRexController, matchesRexController,
            rexCatalogSpecs, resolveRexLaunch, rexEnvironmentEndpoint;

        if (!config.effective.rex.workspace.restoreLast)
            host.clearRexRestoreTarget();
        const versionText = processBuild.info.version_.length
            ? processBuild.info.version_ : "dev";
        prepareRexSsh();
        auto launch = resolveRexLaunch(config.effective, null, null, rexEnvironmentEndpoint());
        applySavedRexSession(launch, config.effective, host.rexRestoreHostId,
            host.rexRestoreSessionId);
        host.syncRexCatalogs(rexCatalogSpecs(config.effective, versionText, launch));
        if (!launch.enabled)
        {
            if (host.rex !is null && !launch.isOnDemand)
                host.detachRex();
            return;
        }
        if (matchesRexController(host.rex, launch, config.effective))
            return;
        host.attachRex(makeRexController(launch, config.effective, versionText));
    }

    /// Readies what SSH connections to Rex hosts need (`TRX2`): where an approved key and
    /// a secret are kept. Call it before any connects.
    void prepareRexSsh() @system
    {
        import rex_setup : retireRexHosts;

        if (host.onRexHostKey is null)
        {
            auto self = &this;
            host.onRexHostKey = (string id, string key) { self.pinRexHost(id, key); };
            version (linux)
            {
                import secret_store : SecretService;

                if (auto store = SecretService.ofSession)
                    host.rexDesk.store = store;
            }
        }
        retireRexHosts(host.knownRexHosts, config.effective, host.rexDesk);
    }

    // The user approved the SSH key of a host (`TRX2`).
    private void pinRexHost(string hostId, string fingerprint) @system
    {
        import std.algorithm.searching : canFind;
        import settings_store : pinRexHost;
        import sparkles.base.logger : warning;
        import surfaces : Surface;

        // An open page would write its older copy over the pin.
        if (settingsPage !is null && host.surfaces.stack.canFind!(s => s is cast(Surface) settingsPage)
            && settingsPage.pinRexHost(hostId, fingerprint))
            return;
        bool isSaved;
        if (const failure = pinRexHost(config, hostId, fingerprint, isSaved))
        {
            warning(i"rex: the SSH host key was not saved: $(failure)");
            host.surfaces.toast("The host key was not saved: " ~ failure);
        }
        else if (!isSaved)
            host.surfaces.toast("Trusted until the terminal closes; save the host to keep it");
    }

    /// A committed page edit, applied to the running window (`TCF8`).
    private void applySettings(uint mask) @system
    {
        import settings_load : colorOverrides;
        import settings_page : applyToWorkspace;
        import settings_store : TerminalApply;
        import sparkles.base.logger : warning;
        import sparkles.terminal_view.protocols : ColorScheme;

        auto c = settings.resolved;
        config.effective = settings.resolved;
        config.fileValue = settings.fileValue;
        config.fileOverlay = settings.fileOverlay;
        applyToWorkspace(host, c);
        if (mask & TerminalApply.rex)
            syncRex();
        string[] warnings;
        if (mask & TerminalApply.colors)
        {
            desktop.followSystem = c.appearance.followSystem;
            desktop.darkColors = colorOverrides(c.appearance.colors.dark,
                "appearance.colors.dark", warnings);
            desktop.lightColors = colorOverrides(c.appearance.colors.light,
                "appearance.colors.light", warnings);
            desktop.current = desktop.followSystem && !desktop.systemDark
                ? ColorScheme.light : ColorScheme.dark;
            foreach (id, tv; host.pool)
                tv.setColorScheme(desktop.current, desktop.currentColors);
            followColors();
        }
        if (mask & (TerminalApply.keys | TerminalApply.lantern))
            keys.configure(c, warnings);
        if (mask & TerminalApply.font)
            fontPending = true;
        foreach (w; warnings)
            warning(i"$(w)");
    }

    /// The guide appearing or closing repaints the pane under it.
    private void noteGuide()
    {
        if (keys.lantern.shown != guideWasShown)
        {
            guideWasShown = keys.lantern.shown;
            if (auto tv = host.focusedView())
                tv.invalidate();
        }
    }

    /// Writes the workspace for the next start (`TSS14`); a failure is logged.
    private void save()
    {
        import std.file : mkdirRecurse;
        import std.path : dirName;

        import sparkles.base.logger : warning;
        import sparkles.wired.json : writeJSONFile;

        if (!statePath.length)
            return;
        // Everything closed: the next start begins afresh.
        if (host.ws.empty)
        {
            import std.file : exists, remove;

            try
                if (statePath.exists)
                    remove(statePath);
            catch (Exception e)
                warning(i"workspace: cannot remove $(statePath): $(e.msg)");
            return;
        }
        try
            mkdirRecurse(statePath.dirName);
        catch (Exception e)
        {
            warning(i"workspace: cannot create $(statePath.dirName): $(e.msg)");
            return;
        }
        auto r = writeJSONFile(host.snapshot, statePath);
        if (r.hasError)
            warning(i"workspace: not saved: $(r.error.toString)");
    }
}
