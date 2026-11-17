/**
The entry point: pick a backend, open it, run the loop (`HST1`, `BKD5`).

An application calls $(LREF run) and never names a canvas, a window, a terminal
or an event source. Which arm it lands on is the `BKD` decision; whether that arm
exists in this build is a configuration question, and the two are resolved
together here.

$(B The fallback goes both ways.) A build without the GPU arm falls to the
terminal, and a platform without the terminal arm — Windows, Android — falls to
the GPU. Only when neither exists does this report a failure, and it says which
sink it wanted rather than opening nothing.
*/
module sparkles.ui_app.run;

import sparkles.ui_app.backend : Backend, BackendPolicy, isInteractive,
    pickBackend, platformForcedBackend;
import sparkles.core_cli.args : failRun, ranOk, RunExpected;
import sparkles.ui_app.host : noDraw, noPrepare, noSetup, noShutdown, quitOnClose, RunConfig,
    windowTitle;

/// Why a run did not happen. `ok` is the only value that means a loop ran.
enum RunOutcome : ubyte
{
    ok,             /// the loop ran and returned
    notInteractive, /// the chosen sink is static — the application renders it
    noBackend,      /// neither arm is available in this build on this platform
    openFailed,     /// the arm was there but would not open
    prepareFailed,  /// the application's `prepare` phase stopped the run, having said why
}

/**
`outcome` as a command's `run()` result (`RunExpected`, from
`sparkles:core-cli`): success for `ok`, and otherwise a failure that says
what `program` lacked, so `runCli` reports it and exits 1.
*/
RunExpected!void asRunResult(RunOutcome outcome, string program) @safe pure nothrow
{
    final switch (outcome)
    {
        case RunOutcome.ok:
            return ranOk();
        case RunOutcome.notInteractive:
            return failRun(program ~ " needs an interactive target: a terminal or a display");
        case RunOutcome.noBackend:
            return failRun(program ~ ": this build carries no interactive backend");
        case RunOutcome.openFailed:
            return failRun(program ~ ": the backend would not open");
        case RunOutcome.prepareFailed:
            return failRun(program ~ ": could not prepare the run");
    }
}

///
@("ui_app.run.asRunResult")
@safe nothrow unittest
{
    assert(!asRunResult(RunOutcome.ok, "lab").hasError);
    const failed = asRunResult(RunOutcome.openFailed, "lab");
    assert(failed.hasError && !failed.error.skipped);
    assert(failed.error.message == "lab: the backend would not open");
}

/// The backends this build actually carries — what `BKD5` falls back across.
struct AvailableArms
{
    bool gui; ///
    bool tui; ///

    /// Whether anything interactive can be opened at all.
    bool any() const @safe pure nothrow @nogc => gui || tui;
}

/// The arms compiled into this build, on this platform.
AvailableArms compiledArms() @safe pure nothrow @nogc
{
    AvailableArms a;
    version (UiAppGui)
        a.gui = true;
    version (UiAppGuiVulkan)
        a.gui = true;
    // Both gates, matching `tui_loop`: the configuration must have brought
    // `sparkles:ui-tui`, AND the platform must have a terminal session.
    version (UiAppTui)
    {
        version (Posix)
        {
            version (Android) {}
            else
                a.tui = true;
        }
    }
    return a;
}

/**
Resolves which backend to actually open.

Separated from $(LREF run) and pure, so the fallback — the part with the
interesting edge cases — is a table of unit tests rather than something only
observable by building three configurations on three platforms.

Params:
    wanted = what the decision (`pickBackend`) chose
    arms = what this build carries
*/
Backend resolveArm(Backend wanted, in AvailableArms arms, out RunOutcome outcome)
    @safe pure nothrow @nogc
{
    outcome = RunOutcome.ok;

    if (!wanted.isInteractive)
    {
        // `html`/`ansi` are the application's to render; a loop has nothing to
        // drive. Reported rather than silently substituted, because a run that
        // asked for HTML and got a window would be surprising in both places.
        outcome = RunOutcome.notInteractive;
        return wanted;
    }

    if (wanted == Backend.gui && arms.gui)
        return Backend.gui;
    if (wanted == Backend.tui && arms.tui)
        return Backend.tui;

    // The other arm, if there is one — a GUI-less build falls to the terminal,
    // and a terminal-less platform falls to the window.
    if (arms.gui)
        return Backend.gui;
    if (arms.tui)
        return Backend.tui;

    outcome = RunOutcome.noBackend;
    return wanted;
}

/**
Opens a backend and runs the frame loop.

`present` builds each frame and `handle` receives each event; both take
`ref Host`, whose concrete type differs per arm and satisfies
$(REF isHost, sparkles,ui_app,host).

$(B The callbacks are `alias` parameters, not values,) because the two arms hand
back $(I different host types) and one application writes its loop once. An
untyped lambda passed by value has no type to deduce — `run(cfg, policy, (ref h)
{ … })` cannot compile — while the same lambda passed by alias is instantiated
against whichever host the chosen arm provides. It reads like any other D
predicate: `run!(present, handle)(cfg, policy)`.

Params:
    present = called to build a frame, as `(ref host)`
    handle = called per event, as `(ref host, in Event)`
    draw = the optional post-display-list phase (`HST13`), as `(ref host)` —
        called inside the frame bracket after the host's operations painted,
        which is the only place a canvas call is valid. Defaults to a no-op.
    setup = the optional setup phase (`HST19`), as `(ref host)` — called once
        after the arm opens and before the first frame, for an application
        that lays out before the loop rather than from inside it. Defaults to
        a no-op.
    shutdown = called once after the loop and its daemons stop, before the
        host's surface closes, as `(ref host)`. Defaults to a no-op.
    close = called for a native window-close request or an ungrabbed terminal
        interrupt, as `(ref host)`. The
        default calls `host.quit()`. A callback may defer that call while
        rendering a decision; native close requests alone no longer close it.
    prepare = the optional prepare phase (`HST21`), as `bool (Backend arm)` —
        called once the arm is chosen and the glibc decision made, before the
        arm opens: the application's effects that must not happen twice go
        here. `false` stops the run with `prepareFailed`. Defaults to a no-op.
    cfg = the run configuration, including the window/font request
    policy = the backend decision's inputs. Its `guiCompiledIn` is overwritten
        with the truth, so a caller cannot accidentally claim an arm this build
        does not carry.

$(B The window runs on its drivers' glibc.) Once the GPU arm is chosen, and
before anything opens the Vulkan loader or libglvnd, `run` takes
$(REF reexecOntoDriverGlibc, sparkles,base,driver_libc): when a driver needs a
newer glibc than the program's own, the program starts again on it, and
everything that ran before `run` runs again. So an application keeps that part
repeatable (parsing, configuration, probing) and does its once-only effects in
`prepare`. The terminal arm, and a run that resolves to no arm, never scan.
*/
RunOutcome run(alias present, alias handle, alias draw = noDraw,
    alias setup = noSetup, alias shutdown = noShutdown, alias close = quitOnClose,
    alias prepare = noPrepare)(in RunConfig cfg, BackendPolicy policy)
{
    const arms = compiledArms();
    policy.guiCompiledIn = arms.gui;

    Backend wanted;
    if (!platformForcedBackend(wanted))
        wanted = pickBackend(policy);

    RunOutcome outcome;
    const arm = resolveArm(wanted, arms, outcome);
    if (outcome != RunOutcome.ok)
        return outcome;

    if (arm == Backend.gui)
    {
        import sparkles.base.driver_libc : logReexecOutcome, reexecOntoDriverGlibc;

        logReexecOutcome(reexecOntoDriverGlibc());
    }
    if (!prepare(arm))
        return RunOutcome.prepareFailed;

    final switch (arm)
    {
        case Backend.gui:
            version (UiAppGuiVulkan)
            {
                import sparkles.ui_app.native_loop : NativeRequest, runNative;
                import sparkles.ui_app.gui_options : fontRequestOf, windowCellsOf;

                NativeRequest req;
                req.title = cfg.windowTitle.idup;
                req.app = cfg.app;
                req.framePalette = cfg.framePalette;
                req.hasFramePalette = cfg.hasFramePalette;
                req.font = fontRequestOf(cfg.gui);
                req.cells = windowCellsOf(cfg.gui);
                req.fontSizePoints = cfg.gui.fontSize;
                req.fontSizePxOverride = cfg.fontSizePxOverride;
                req.extraFontSources = cfg.extraFontSources.dup;
                if (cfg.hasLaunchBackground)
                    req.ground = cfg.launchBackground;
                return runNative!(present, handle, draw, setup, shutdown, close)(cfg, req)
                    ? RunOutcome.ok : RunOutcome.openFailed;
            }
            else version (UiAppGui)
            {
                import sparkles.ui_app.gui_loop : runGui;
                import sparkles.ui_app.gui_setup : GuiRequest;
                import sparkles.ui_app.gui_options : fontRequestOf, windowCellsOf;

                GuiRequest req;
                req.title = cfg.windowTitle.idup;
                req.font = fontRequestOf(cfg.gui);
                req.cells = windowCellsOf(cfg.gui);
                req.fontSizePoints = cfg.gui.fontSize;
                req.targetFps = cfg.targetFps;
                req.fontSizePxOverride = cfg.fontSizePxOverride;
                req.uiFollowsCellFont = cfg.uiFollowsCellFont;
                // `--ui-font`, else the list: this arm reads no desktop settings.
                {
                    import sparkles.appearance.types : SystemAppearance;
                    import sparkles.ui_app.interface_font : uiFontFamilyOf;

                    req.uiFontFamily = uiFontFamilyOf(req.font.ui, SystemAppearance.init);
                }
                req.launchBackground = cfg.launchBackground;
                req.hasLaunchBackground = cfg.hasLaunchBackground;
                // `in` makes the config const; the request owns a mutable slice.
                req.extraFontSources = cfg.extraFontSources.dup;
                req.traceSink = cfg.traceSink;

                return runGui!(present, handle, draw, setup, shutdown)(cfg, req)
                    ? RunOutcome.ok : RunOutcome.openFailed;
            }
            else
                return RunOutcome.noBackend;

        case Backend.tui:
            // Gated on the configuration alone, like the GUI arm — never on
            // `__traits(compiles, …)`. A compile guard here turned any error
            // in `tui_loop` into a build that silently had no terminal arm.
            version (UiAppTui)
            {
                version (Posix)
                {
                    version (Android)
                        return RunOutcome.noBackend;
                    else
                    {
                        import sparkles.ui_app.tui_loop : runTui;

                        return runTui!(present, handle, draw, setup, shutdown, close)(cfg)
                            ? RunOutcome.ok : RunOutcome.openFailed;
                    }
                }
                else
                    return RunOutcome.noBackend;
            }
            else
                return RunOutcome.noBackend;

        case Backend.html:
        case Backend.ansi:
            return RunOutcome.notInteractive;
    }
}

// ---------------------------------------------------------------------------
// Tests — the fallback matrix, with no arm actually opened.
// ---------------------------------------------------------------------------

@("ui_app.run.resolveArmPrefersWhatWasChosen")
@safe pure nothrow @nogc
unittest
{
    enum both = AvailableArms(gui: true, tui: true);
    RunOutcome o;

    assert(resolveArm(Backend.gui, both, o) == Backend.gui && o == RunOutcome.ok);
    assert(resolveArm(Backend.tui, both, o) == Backend.tui && o == RunOutcome.ok);
}

@("ui_app.run.resolveArmFallsBackBothWays")
@safe pure nothrow @nogc
unittest
{
    RunOutcome o;

    // A build without the GPU arm runs the terminal — the `-c tui` case, and
    // what a headless install gets.
    enum tuiOnly = AvailableArms(gui: false, tui: true);
    assert(resolveArm(Backend.gui, tuiOnly, o) == Backend.tui && o == RunOutcome.ok);

    // A platform without the terminal arm runs the window. This is the
    // direction the plan originally missed: Android and Windows have no
    // `TerminalSession` at all, so "fall back to the terminal" is not a
    // universal answer.
    enum guiOnly = AvailableArms(gui: true, tui: false);
    assert(resolveArm(Backend.tui, guiOnly, o) == Backend.gui && o == RunOutcome.ok);

    // Neither: reported, not papered over.
    enum none = AvailableArms.init;
    assert(!none.any);
    resolveArm(Backend.gui, none, o);
    assert(o == RunOutcome.noBackend);
}

@("ui_app.run.staticSinksAreHandedBack")
@safe pure nothrow @nogc
unittest
{
    // `html`/`ansi` are the application's to render. A loop cannot drive them,
    // and substituting a window for a requested HTML render would surprise in
    // both directions — so the outcome says so and the backend is unchanged.
    enum both = AvailableArms(gui: true, tui: true);
    RunOutcome o;

    assert(resolveArm(Backend.html, both, o) == Backend.html);
    assert(o == RunOutcome.notInteractive);

    assert(resolveArm(Backend.ansi, both, o) == Backend.ansi);
    assert(o == RunOutcome.notInteractive);
}

@("ui_app.run.compiledArmsMatchesThisBuild")
@safe pure nothrow @nogc
unittest
{
    const a = compiledArms();

    // The unittest configuration takes the widest closure, so both arms are
    // here — which is what lets the recording target be checked against them.
    version (UiAppGui)
        assert(a.gui);
    else
        assert(!a.gui);

    version (UiAppTui)
    {
        version (Android)
            assert(!a.tui, "the surface IS the application; there is no terminal");
        else version (Posix)
            assert(a.tui);
        else
            assert(!a.tui, "the terminal session type is Posix-only");
    }
    else
        assert(!a.tui, "this configuration did not bring sparkles:ui-tui");
}

@("ui_app.run.instantiates")
@system
unittest
{
    import sparkles.input : Event;

    // `run` dispatches to arms that are themselves templates, so nothing here
    // is analysed until it is instantiated. Both host types are reachable from
    // one call site only through the version-gated branches, which is exactly
    // what this checks.
    // One loop, both arms. The `final switch` in `run` compiles every branch,
    // so this instantiates the callbacks against BOTH host types — which is
    // the property that makes "an application never names a canvas" true
    // rather than aspirational.
    // run must compile against both arms — compiled for real, never called, so a failure is the
    // compiler's own diagnostic rather than a gagged `__traits(compiles)`.
    static void typeCheck4()
    {
        RunConfig cfg;
        BackendPolicy policy;
        run!(
            (ref h) { h.requestFrame(); },
            (ref h, in Event e) { h.quit(); },
        )(cfg, policy);
    }

    // With every phase supplied, including `HST19`'s — the shape a migrated
    // application uses, where the setup phase is what lays out against a
    // surface that does not exist until the arm has opened it.
    // the setup and draw phases must compile against both arms — compiled for real, never called, so a failure is the
    // compiler's own diagnostic rather than a gagged `__traits(compiles)`.
    static void typeCheck5()
    {
        RunConfig cfg;
        BackendPolicy policy;
        run!(
            (ref h) { h.requestFrame(); },
            (ref h, in Event e) { h.quit(); },
            (ref h) { auto c = h.canvas; },
            (ref h) { const sz = h.size; },
        )(cfg, policy);
    }

    // And `HST21`'s prepare phase, which takes the arm rather than a host.
    static void typeCheck6()
    {
        import sparkles.ui_app.host : noShutdown, quitOnClose;

        RunConfig cfg;
        BackendPolicy policy;
        run!(
            (ref h) { h.requestFrame(); },
            (ref h, in Event e) { h.quit(); },
            noDraw, noSetup, noShutdown, quitOnClose,
            (Backend arm) => arm == Backend.gui,
        )(cfg, policy);
    }
}
