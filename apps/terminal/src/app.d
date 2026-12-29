/**
The shell: resolve the configuration, run the terminal component.

Everything the emulator $(I is) lives in `sparkles:terminal-view`
(`TerminalView`, a `runApp` component); everything the window/font/backend
side is lives in `sparkles:ui-app`. The desktop flags are `TerminalCli`
($(MREF cli)); this file loads the build-info section and runs the window.
*/
module app;

import cli : commandLine, TerminalCli, guiOptionsFrom, parsedLaunch, viewOptionsFrom;
import settings : ScrollbarWidth;
import settings_load : loadTerminalConfig, LoadedConfig;
import desktop_terminal : DesktopTerminal;
import logging : desktopStateDir;
import sparkles.core_cli.args : CommandNode, runCli;
import sparkles.terminal_view.component : TerminalViewOptions;
import sparkles.wired.json : readJSONFile;
import workspace : PaneSpec, SavedWorkspace;
import sparkles.terminal_view.notification_log : NotificationRoute;
import sparkles.terminal_view.osc_scan : Notification;
import sparkles.terminal_view.core : logBuildInfo;
import sparkles.terminal_view.log : routeTraceLog;
import sparkles.ui_app.backend : Backend;
import sparkles.ui_app.host : PointerUnit, RunConfig;
import sparkles.ui_app.run : RunOutcome;
import sparkles.ui_app.run_app : runApp;

int main(string[] args)
{
    version (Android)
    {
        import android_app : androidMain;

        return androidMain();
    }
    else
    {
        // Run as the opener (`xdg-open`, `open` on macOS, `sparkles-open`: the
        // shims on every session's PATH, `TDV4`): ask the pane's terminal to
        // open the file (`TDV15`), or hand it to the next opener.
        import open_request : isShimName, openShim;

        if (args.length && isShimName(args[0]))
            return openShim(args);
        return runCli!TerminalCli(args);
    }
}

/// The file log and the build line: the first of the window's once-only
/// effects, so `--version`, `config` and a re-executed start write neither twice.
private void startDesktopLog()
{
    import sparkles.base.driver_libc : thisProgramPath;

    import about_page : adoptBuild, processBuild;
    import logging : installTerminalLog;

    installTerminalLog(desktopStateDir());
    adoptBuild(thisProgramPath);
    const name = processBuild.info.name.length ? processBuild.info.name : "sparkles:terminal";
    logBuildInfo(processBuild.info.version_, processBuild.info.commitLabel, name);
}

/// The window. `cli.TerminalCli.run` calls this; the unittest build excludes
/// this module, so that call stays inside the template.
int launchDesktop(ref CommandNode!TerminalCli node)
{
    import std.array : join;
    import std.file : exists, getcwd;
    import std.path : buildPath;
    import std.stdio : stderr;
    import std.string : toStringz;
    {
        import std.process : environment;
        import chrome : debugHitBoxes;

        debugHitBoxes = environment.get("SPARKLES_DEBUG_HITS", "").length > 0;
    }

    import sparkles.base.logger : warning;

    auto launch = parsedLaunch(node);
    const configPath = launch.configPath;
    const windowCols = launch.windowCols;
    const windowRows = launch.windowRows;
    const debugScreenshotAndExit = launch.debugScreenshot;
    const command = launch.command;

    auto lc = loadTerminalConfig(configPath, null);
    foreach (f; launch.flags)
        lc.applyCli(f.overlay, f.flag);
    if (launch.badExit.length)
        lc.warnings ~= "config: --exit-behavior " ~ launch.badExit ~ " is not one of "
            ~ "close, wait-for-key, hold, hold-on-failure — the flag was ignored";

    RunConfig cfg = {
        title: "sparkles:terminal",
        gui: guiOptionsFrom(lc.effective, windowCols, windowRows),
        native: node.value.native,
        keyRelease: true, // the terminal-grade keyboard (kitty releases)
        uiFollowsCellFont: true, // chrome text at the terminal's size
        fractionalScroll: true, // scrolled between cells (`LAY7`)
        traceSink: &routeTraceLog, // raylib's own log joins ours (TPG7)
    };
    // The interface face: the desktop's unless `--ui-font` names one.
    cfg.gui.interfaceFont = node.value.interfaceFont;
    // The panes and the chrome take the mouse as events, in pixels
    // (`WorkspaceHost.notePointer`), on every arm.
    cfg.pointerUnit = PointerUnit.pixels;

    // Stack-pinned: the panes' delegates hold pointers into the workspace.
    DesktopTerminal app;
    bool shotPending = debugScreenshotAndExit;
    string openDir;
    scope (exit)
        if (openDir.length)
        {
            import open_request : removeOpenDir;

            removeOpenDir(openDir);
        }

    // Everything from here on happens once (`HST21`): `run` calls this after
    // the glibc decision that may start the program again, and before the
    // window opens. Above, only parsing and reading configuration, which a
    // restarted program repeats harmlessly; here, the log file, the session
    // bus, the openers written to disk and the shells.
    bool startSession(Backend)
    {
        startDesktopLog();
        // The session bus first: the portal's light/dark preference picks the
        // scheme the panes open in (`TPR13`).
        app.desktop.start(lc.effective, lc.warnings);
        auto base = viewOptionsFrom(lc.effective, systemDark: app.desktop.systemDark, lc.warnings);
        app.host.onExit = lc.effective.behaviour.onExit;
        app.host.labels = lc.effective.ui.buttonLabels;
        app.host.overlayStyle = lc.effective.ui.overlayStyle;
        app.host.notificationsConfig = lc.effective.notifications;
        app.host.tabsOpener = lc.effective.ui.tabsOpener;
        app.host.paneChrome = lc.effective.ui.paneChrome;
        app.host.viewerLineNumbers = lc.effective.viewer.lineNumbers;
        app.host.viewerCodeLineNumbers = lc.effective.viewer.codeLineNumbers;
        app.host.wideBars = lc.effective.scrollbar.touchWidth == ScrollbarWidth.wide;
        app.host.linkTap = lc.effective.links.tap;
        app.host.linkLongPress = lc.effective.links.longPress;
        app.host.linkSchemes = lc.effective.links.schemes.dup;
        app.host.treeHint = "Ctrl+Shift+P  tabs and panes";
        app.host.paneOptions = (in PaneSpec spec, bool shell) {
            // The configuration as it is now: the settings page edits it live.
            string[] reported; // at start, below
            TerminalViewOptions o = viewOptionsFrom(app.config.effective,
                systemDark: app.desktop.systemDark, reported);
            o.shellCommand = shell || !spec.command.length ? null : spec.command.toStringz;
            o.cwd = spec.cwd.length ? spec.cwd.toStringz : null;
            // The scheme the panes are in now, and the pane's notifications to the
            // desktop (`TPR11`), naming it so a click can come back to it.
            o.colors = app.desktop.currentColors;
            const id = spec.id;
            o.hooks.notify = (in Notification n, NotificationRoute route) {
                auto tv = app.host.pool.byId(id);
                app.desktop.notify(id, n, route, tv !is null ? tv.title : null);
            };
            // The debug capture belongs to the first pane only.
            o.debugScreenshotAndExit = shotPending;
            shotPending = false;
            return o;
        };
        // Every key goes through the terminal's table first (`TKM1`).
        app.keys.configure(lc.effective, lc.warnings);
        app.selection.useDesktop(lc.effective, app.keys.table);
        app.config = lc;
        app.followColors();

        // Files opened from a pane open in the app (`TDV1`–`TDV4`, `TDV15`): the
        // sessions find this terminal's openers first on their PATH, which ask
        // the pane's terminal in-band. The viewer wears the chrome's colours (`TDV7`).
        import open_request : installOpenShim;
        import settings : OpenTarget;
        import workspace_host : placementFor;

        app.host.openPlacement = placementFor(lc.effective.open.target);
        app.host.creditsPath = bundledCredits();
        app.host.setViewerColors(app.chromeFg, app.chromeBg);
        app.host.openInApp = lc.effective.open.intercept
            && lc.effective.open.target != OpenTarget.external;
        if (app.host.openInApp)
            openDir = installOpenShim();

        // The last session's tabs and splits (`TSS14`), unless a command was
        // given — then that command is the session.
        app.statePath = buildPath(desktopStateDir(), "sparkles-terminal", "workspace.json");
        bool restoredSession;
        if (!command.length && lc.effective.behaviour.restore && app.statePath.exists)
        {
            auto saved = readJSONFile!SavedWorkspace(app.statePath);
            if (saved.hasError)
                lc.warnings ~= "workspace: " ~ app.statePath ~ " was not restored: "
                    ~ saved.error.toString;
            else
                restoredSession = app.host.restore(saved.value);
        }
        if (!restoredSession && !app.host.start(getcwd(), commandLine(command)))
        {
            stderr.writeln("Error: could not start a pane.");
            return false;
        }
        // Rex (`TRX`): connect when an endpoint is named by the flag, REX_SERVER or the first saved host.
        import std.conv : to;
        import sparkles.rex : RexEndpoint;

        foreach (i, host; lc.effective.rex.hosts)
        {
            if (host.endpoint.length == 0)
            {
                lc.warnings ~= "rex.hosts[" ~ i.to!string ~ "]: endpoint is empty";
                continue;
            }
            auto checked = RexEndpoint.parse(host.endpoint);
            if (checked.hasError)
                lc.warnings ~= "rex.hosts[" ~ i.to!string ~ "]: " ~ checked.error.toString;
        }

        string rexEndpoint = launch.rexEndpoint;
        string rexLabel, rexHostId;
        string preferredSession = launch.rexSession;
        if (rexEndpoint.length == 0)
        {
            import std.process : environment;
            rexEndpoint = environment.get("REX_SERVER", "");
        }
        if (rexEndpoint.length == 0 && lc.effective.rex.hosts.length)
        {
            const host = lc.effective.rex.hosts[0];
            rexEndpoint = host.endpoint;
            rexLabel = host.label;
            rexHostId = host.id;
        }
        if (rexEndpoint.length)
        {
            import about_page : processBuild;
            import rex_host : RexController;

            auto ep = RexEndpoint.parse(rexEndpoint);
            if (ep.hasError)
                lc.warnings ~= "rex: " ~ ep.error.toString;
            else
            {
                const conn = lc.effective.rex.connection;
                int connectTimeout = conn.connectTimeoutMs;
                if (rexHostId.length && lc.effective.rex.hosts.length
                    && lc.effective.rex.hosts[0].connectTimeoutMs > 0)
                    connectTimeout = lc.effective.rex.hosts[0].connectTimeoutMs;
                auto ctl = new RexController(ep.value,
                    rexHostId.length ? rexHostId : ep.value.toString,
                    rexLabel.length ? rexLabel : lc.effective.rex.clientLabel,
                    processBuild.info.version_.length ? processBuild.info.version_ : "dev",
                    preferredSession.length ? preferredSession : null,
                    connectTimeout, conn.requestTimeoutMs, conn.reconnect,
                    conn.retryDelayMs);
                app.host.attachRex(ctl);
            }
        }
        foreach (w; lc.warnings)
            warning(i"$(w)");
        app.host.reportConfigWarnings(lc.warnings);
        return true;
    }
    app.prepareSession = &startSession;

    const outcome = runApp(app, cfg);

    final switch (outcome)
    {
        case RunOutcome.ok:
            return 0;
        case RunOutcome.prepareFailed:
            return 1; // `startSession` said why
        case RunOutcome.notInteractive:
        case RunOutcome.noBackend:
            stderr.writeln("Error: no window to open a terminal in.");
            return 1;
        case RunOutcome.openFailed:
            stderr.writeln("Error: could not open a window or load the font '",
                cfg.gui.font, "'.");
            return 1;
    }
}

/**
The credits document (`TPG15`): beside the executable in an installed build
(`share/sparkles-terminal/credits/`, staged with its licence texts), else the
repository's `docs/credits/` for a build run from the tree — whose licence
includes then show as located errors, the texts being staged only by Nix.
*/
private string bundledCredits()
{
    import std.file : exists;
    import std.path : buildNormalizedPath, dirName;
    import sparkles.base.driver_libc : thisProgramPath;

    const bin = thisProgramPath.dirName;
    foreach (dir; ["../share/sparkles-terminal/credits", "../../../docs/credits"])
    {
        const doc = buildNormalizedPath(bin, dir, "terminal.md");
        if (doc.exists)
            return doc;
    }
    return null;
}
