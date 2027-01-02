/**
The workspace with a real Rex server (`TRX4`, `TRX8`, `TRX9`).

Like the tests of `sparkles:rex`, each is skipped without `SPARKLES_REX_SERVER`
(docs/specs/terminal/testing.md). They run the frame loop's part without a window: each
pass happens because an update raised the host's signal.
*/
module rex_live_test;

version (linux)  :
version (unittest)  :

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.iteration : map, splitter;
import std.algorithm.searching : canFind;
import std.array : array;
import std.conv : text, to;
import std.file : exists, readText;
import std.format : format;
import std.json : JSONValue;
import std.path : buildPath;

import rex_host : RexController;
import sparkles.base.sync : AutoResetEvent;
import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.live_server : LiveRexServer, LiveSession, RexRelay, RexRelayKind;
import sparkles.terminal_view.component : TerminalView, TerminalViewOptions;
import sparkles.terminal_view.input : ExitBehavior;
import sparkles.test_runner.skip : skipTest;
import sparkles.ui.components.dock : PaneId;
import sparkles.ui_app.wake : WakeSignal;
import workspace : PaneSpec;
import workspace_host : SignalledHost, WorkspaceHost;

private LiveRexServer startServer() @system
{
    if (!LiveRexServer.isAvailable)
        skipTest(LiveRexServer.skipReason);
    return LiveRexServer.start;
}

/// The application without its window: a local shell, and a loop that sleeps until it is woken.
private final class App
{
    WorkspaceHost* host;
    SignalledHost h;
    private AutoResetEvent sleeping;

    this() @system
    {
        static immutable(char)*[4] argv = ["sh", "-c",
            "printf 'LOCAL-READY\\n'; while :; do sleep 1; done", null];
        host = new WorkspaceHost;
        host.paneOptions = (in PaneSpec spec, bool shell) => spec.remote ? TerminalViewOptions.init
            : TerminalViewOptions(program: "/bin/sh", argv: cast(const(char)*[]) argv[],
                exitBehavior: ExitBehavior.hold);
        h = SignalledHost(new WakeSignal);
        h.wakeSignal.attach(() nothrow @nogc { sleeping.set(); });
    }

    void stop() @system
    {
        h.wakeSignal.detach();
        if (host.rex !is null)
            host.rex.stop();
        cast(void) host.pool.closeAll();
    }

    void attach(string endpoint, string session, bool takeControl = true) @system
    {
        host.attachRex(new RexController(RexEndpoint.parse(endpoint).value, "live", null, "test",
            session, 2000, 2000, true, 50, takeControl));
    }

    /// Runs frame passes until `holds`; they are due only when something came.
    bool until(scope bool delegate() @system holds, Duration within = 10.seconds) @system
    {
        for (const deadline = MonoTime.currTime + within;;)
        {
            h.wakeSignal.beginPass();
            host.pollRex(h);
            foreach (id, tv; host.pool)
                if (tv.opts.remote && tv.s.terminal is null)
                    tv.openRemote(80, 24, 8, 16);
            if (holds())
                return true;
            if (MonoTime.currTime >= deadline)
                return false;
            // What `holds` looks at may be the server's, which wakes nobody here.
            cast(void) sleeping.waitUntil(MonoTime.currTime + 50.msecs);
        }
    }

    TerminalView* pane(in LiveSession session) @system
    {
        if (auto id = session.block in host.rexPane)
            return host.pool.byId(*id);
        return null;
    }

    string screen(in LiveSession session) @system
    {
        auto tv = pane(session);
        return tv !is null && tv.s.terminal !is null ? tv.screenText : null;
    }

    /// As the pane's encoder does for a key.
    void type(in LiveSession session, string keys) @system
    {
        host.rexBridges[host.rexPane[session.block]].send(cast(const(ubyte)[]) keys);
    }
}

/// A terminal that writes what it is sent on its screen, and keeps it in `typed`.
private LiveSession makeEcho(LiveRexServer server) @system
{
    auto session = server.makeSession("echo", ["/bin/sh", "-c",
        "stty raw -echo; printf 'READY '; exec tee \"$HOME/typed\""]);
    const deadline = MonoTime.currTime + 5.seconds;
    while (!server.screenOf(session).canFind("READY"))
        assert(MonoTime.currTime < deadline, "the program did not start");
    return session;
}

private string typed(LiveRexServer server) @system
{
    const file = buildPath(server.home, "typed");
    return file.exists ? readText(file) : null;
}

private string key(uint i) @safe => format!"k%03d "(i);

private uint[] keysIn(string screen) @safe
{
    import std.algorithm.iteration : filter;
    import std.algorithm.searching : startsWith;
    import std.string : split;

    return screen.split.filter!(w => w.length == 4 && w.startsWith("k")).map!(w => w[1 .. $].to!uint).array;
}

private uint[] upTo(uint n) @safe
{
    import std.range : iota;

    return iota(n).array;
}

private string ownerOf(LiveRexServer server, in LiveSession session) @system
{
    auto block = server.viewOf(session.id)["windows"][0]["layers"][0]["blocks"][0];
    auto owner = "owner" in block.object;
    return owner is null || owner.isNull ? null : owner.str;
}

@("rex_live.app.detachingRestoresTheLocalWorkspace")
@system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    const session = makeEcho(server);
    auto app = new App;
    scope (exit) app.stop();

    assert(app.host.start("/tmp", null));
    const localId = app.host.ws.focused;
    auto local = app.host.pool.byId(localId);
    assert(local.openCore(40, 4, 0, 0));
    assert(app.until(() { local.pump(); return local.screenText.canFind("LOCAL-READY"); }));
    const pid = local.s.child;

    app.attach(server.endpoint, session.id);
    assert(app.until(() => app.screen(session).canFind("READY")), app.screen(session));
    app.type(session, key(0));
    assert(app.until(() => keysIn(app.screen(session)) == [0]), app.screen(session));
    assert(app.until(() => ownerOf(server, session).length != 0), "it takes control");

    app.host.detachRex();
    assert(app.host.ws.focused == localId && app.host.pool.byId(localId) is local);
    assert(local.s.child == pid && !local.s.childExited && local.screenText.canFind("LOCAL-READY"));
    // The session goes on without the application.
    assert(app.until(() => ownerOf(server, session).length == 0), "it gives control back");
    assert(server.screenOf(session).canFind("k000"));
}

@("rex_live.app.inputAndOutputSurviveDroppedConnections")
@system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto relay = new RexRelay(server.socketPath);
    scope (exit) relay.stop();
    const session = makeEcho(server);
    auto app = new App;
    scope (exit) app.stop();
    app.attach(text("ws://127.0.0.1:", relay.port), session.id);
    assert(app.until(() => app.screen(session).canFind("READY")));

    // The data connection drops while keys go out on the other one: each key arrives
    // once, and the mirror shows each once.
    uint next;
    foreach (round; 0 .. 4)
    {
        foreach (_; 0 .. 5)
            app.type(session, key(next++));
        assert(relay.drop(RexRelayKind.data) == 1);
        foreach (_; 0 .. 5)
            app.type(session, key(next++));
        assert(app.until(() => keysIn(app.screen(session)) == upTo(next)), app.screen(session));
    }
    assert(keysIn(typed(server)) == upTo(next));

    // The control connection drops in the middle of typing. Keys may be lost with it, but
    // none comes twice, late or after one that was typed later.
    foreach (_; 0 .. 20)
        app.type(session, key(next++));
    assert(relay.drop(RexRelayKind.control) == 1);
    foreach (_; 0 .. 5)
        app.type(session, key(next++));
    assert(app.until(() => relay.opened(RexRelayKind.control) == 2 && app.host.rexConnected
        && app.host.rex.isOnline));
    const last = next++;
    app.type(session, key(last));
    assert(app.until(() => keysIn(app.screen(session)).canFind(last)), app.screen(session));
    const arrived = keysIn(typed(server));
    foreach (i; 1 .. arrived.length)
        assert(arrived[i - 1] < arrived[i], text("twice or out of order: ", arrived));
    assert(arrived[0 .. 40] == upTo(40) && arrived[$ - 1] == last);
    assert(keysIn(app.screen(session)) == arrived, app.screen(session));
}

@("rex_live.app.twoClientsContendForSizeAndControl")
@system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    const session = makeEcho(server);
    auto first = new App, second = new App;
    scope (exit) { first.stop(); second.stop(); }

    bool hasSize(App app, uint cols, uint rows)
    {
        auto tv = app.pane(session);
        return tv !is null && tv.s.terminal !is null && tv.s.cols == cols && tv.s.rows == rows;
    }

    void resize(App app, ushort cols, ushort rows)
    {
        app.host.rexBridges[app.host.rexPane[session.block]].requestResize(cols, rows, 8, 16);
    }

    first.attach(server.endpoint, session.id);
    assert(first.until(() => first.screen(session).canFind("READY")));
    assert(first.until(() => ownerOf(server, session) == first.host.rexClientId));
    resize(first, 100, 30);
    assert(first.until(() => hasSize(first, 100, 30)), "the owner's size");

    second.attach(server.endpoint, session.id);
    assert(second.until(() => second.screen(session).canFind("READY")));
    assert(second.until(() => ownerOf(server, session) == second.host.rexClientId), "the later one takes it");
    resize(second, 90, 20);
    assert(second.until(() => hasSize(second, 90, 20)));
    assert(first.until(() => hasSize(first, 90, 20)), "the mirror follows the owner");

    // Control stays with who took it last: the other one does not take it back by itself.
    cast(void) first.until(() => false, 300.msecs);
    assert(ownerOf(server, session) == second.host.rexClientId);

    // Without control a client's size counts for nothing.
    resize(first, 70, 10);
    first.type(session, key(1));
    assert(first.until(() => keysIn(first.screen(session)) == [1]), "typing needs no control");
    assert(second.until(() => keysIn(second.screen(session)) == [1]));
    assert(hasSize(first, 90, 20) && hasSize(second, 90, 20));

    second.host.detachRex();
    assert(first.until(() => ownerOf(server, session) != second.host.rexClientId));
}

@("rex_live.app.layoutChangesGoThroughTheServer")
@system unittest
{
    import keymap : KeyCommand, TermCommand;
    import rex_host : RexSide;
    import sparkles.ui.geometry : Rect;

    auto server = startServer();
    scope (exit) server.stop();
    const session = server.makeSession("layout");
    auto app = new App, other = new App;
    scope (exit) { app.stop(); other.stop(); }
    app.attach(server.endpoint, session.id);
    other.attach(server.endpoint, session.id, false);

    void both(scope bool delegate(App) @system holds, string what) @system
    {
        foreach (one; [app, other])
            assert(one.until(() => holds(one)), text(what, ": ", server.viewOf(session.id)));
    }

    const(JSONValue) window(size_t i = 0) => server.viewOf(session.id)["windows"][i];

    string blockOf(App one, size_t tab, size_t pane) @system
        => one.host.ws.spec(one.host.ws.panesOf(tab)[pane]).rexBlockId;

    both(one => one.host.ws.tabs.length == 1, "attached");
    app.host.rex.split(session.block, true);
    both(one => one.host.ws.panesOf(0).length == 2, "split");
    const second = blockOf(app, 0, 1);
    assert(second != session.block);

    // A border: both clients show what the server says.
    cast(void) app.host.rex.resizeSplit(session.block, second, false, 0.25);
    bool isQuarter(App one) @system
    {
        const nodes = one.host.ws.tabs[0].layout.nodes;
        foreach (ref n; nodes)
            if (n.weight == 250_000)
                return true;
        return false;
    }
    both(&isQuarter, "a quarter");

    // Names, with what a shell or JSON would take amiss.
    cast(void) app.host.rex.renameBlock(second, "logs \"a\" $(b) ё");
    cast(void) app.host.rex.renameWindow(session.window, "build");
    both(one => one.host.ws.tabs[0].titlePin == "build"
        && one.host.ws.spec(one.host.rexPane[second]).titlePin == "logs \"a\" $(b) ё", "renamed");
    cast(void) app.host.rex.renameWindow(session.window, null);
    both(one => one.host.ws.tabs[0].titlePin != "build", "the default name again");

    // To the other side, over the others, and back.
    cast(void) app.host.rex.moveBlock(second, session.block, RexSide.left);
    both(one => blockOf(one, 0, 0) == second, "moved");
    cast(void) app.host.rex.floatBlock(second, [0.25, 0.25, 0.5, 0.5]);
    both(one => one.host.ws.tabs[0].floats.length == 1 && one.host.ws.tabs[0].floats[0].width == 0.5, "floats");
    const layer = app.host.ws.tabs[0].floats[0].layerId;
    cast(void) app.host.rex.resizeLayer(layer, [0, 0, 0.75, 0.5]);
    both(one => one.host.ws.tabs[0].floats[0].width == 0.75 && one.host.ws.tabs[0].floats[0].x == 0, "sized");
    cast(void) server.call("session.set_layer_state", JSONValue(["session_id": session.id, "layer_id": layer,
        "state": "minimized"]));
    both(one => one.host.ws.tabs[0].floats[0].minimized, "minimized by another client");
    cast(void) app.host.rex.restoreLayer(layer);
    both(one => !one.host.ws.tabs[0].floats[0].minimized, "restored");
    cast(void) app.host.rex.moveBlock(second, session.block, RexSide.below);
    both(one => one.host.ws.tabs[0].floats.length == 0 && one.host.ws.panesOf(0).length == 2, "tiled again");

    // Tabs, and a pane from one to another.
    app.host.rex.newTab();
    both(one => one.host.ws.tabs.length == 2, "a second tab");
    const third = blockOf(app, 1, 0);
    const newest = app.host.ws.spec(app.host.ws.panesOf(1)[0]).rexWindowId;
    cast(void) app.host.rex.moveWindow(newest, session.window);
    both(one => blockOf(one, 0, 0) == third, "the second one is first");
    cast(void) app.host.rex.moveWindow(newest, null);
    both(one => blockOf(one, 1, 0) == third, "and last");
    cast(void) app.host.rex.moveBlock(second, third, RexSide.right);
    both(one => one.host.ws.panesOf(1).length == 2 && blockOf(one, 1, 1) == second, "into another tab");

    // A command of the user's in a new pane, on the server's side.
    app.host.rex.splitRunning(session.block, "printf '%s|' 'a  b' \"$PWD\"; sleep 60", "/");
    both(one => one.host.ws.panesOf(0).length == 2, "a pane for the command");
    const ran = LiveSession(session.id, session.window, blockOf(app, 0, 1));
    assert(app.until(() => server.screenOf(ran).canFind("a  b|/|")), server.screenOf(ran));

    // Refusals: a pane that is gone. The layout and the connection stay.
    const gone = app.host.rex.moveBlock(second, "block:00000000-0000-0000-0000-000000000000", RexSide.left);
    assert(gone != 0 && app.until(() => app.host.surfaces.toasts.length != 0), "the refusal is shown");
    assert(app.host.ws.panesOf(1).length == 2 && app.host.rex.isOnline);
}

@("rex_live.app.aWorkspaceBeyondTheLocalLimits")
@system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    const session = server.makeSession("large", ["/bin/sh", "-c", "exec cat"]);

    JSONValue cat() => JSONValue(["block": JSONValue(["flavor": JSONValue("com.superlogical.terminal.shell"),
        "options": JSONValue(["shell": JSONValue("none"), "command": JSONValue(["/bin/sh", "-c", "exec cat"])])])]);
    // 20 panes in one window, and 34 more windows.
    JSONValue layout = cat();
    foreach (_; 0 .. 19)
        layout = JSONValue(["split": JSONValue(["direction": JSONValue("horizontal"), "before": cat(), "after": layout])]);
    cast(void) server.call("session.new_window", JSONValue(["session_id": JSONValue(session.id), "layout": layout]));
    foreach (_; 0 .. 34)
        cast(void) server.call("session.new_window", JSONValue(["session_id": JSONValue(session.id), "layout": cat()]));

    auto app = new App;
    scope (exit) app.stop();
    app.attach(server.endpoint, session.id, false);
    assert(app.until(() => app.host.ws.tabs.length == 36, 20.seconds), text(app.host.ws.tabs.length));
    assert(app.host.ws.panesOf(1).length == 20 && app.host.rexPane.length == 55);
    // The last one is as alive as the first.
    const last = LiveSession(session.id, null, app.host.ws.spec(app.host.ws.panesOf(35)[0]).rexBlockId);
    assert(app.until(() => app.pane(last) !is null && app.pane(last).s.terminal !is null));
    app.type(last, "here\r");
    assert(app.until(() => app.screen(last).canFind("here")), app.screen(last));
}

@("rex_live.app.activityNotificationsAndCopies")
@system unittest
{
    import sparkles.terminal_view.notification_log : NotificationRoute;
    import sparkles.terminal_view.osc_scan : Notification;
    import sparkles.terminal_view.program_status : ProgramState;

    auto server = startServer();
    scope (exit) server.stop();
    auto relay = new RexRelay(server.socketPath);
    scope (exit) relay.stop();
    const session = server.makeSession("reports", ["/bin/sh", "-c",
        "stty -echo; set -m; while read -r line; do eval \"$line\"; done"]);
    auto owner = new App, other = new App;
    scope (exit) { owner.stop(); other.stop(); }

    string[][App] copies, alerts;
    void watch(App one) @system
    {
        auto hooks = &one.pane(session).opts.hooks;
        hooks.clipboardWrite = (scope const(char)[] copied) { copies[one] ~= copied.idup; };
        hooks.notify = (in Notification n, NotificationRoute route) { alerts[one] ~= text(n.title, "|", n.body); };
    }

    owner.attach(text("ws://127.0.0.1:", relay.port), session.id);
    assert(owner.until(() => owner.pane(session) !is null));
    other.attach(server.endpoint, session.id, false);
    assert(other.until(() => other.pane(session) !is null));
    watch(owner);
    watch(other);
    assert(owner.until(() => owner.host.ws.spec(owner.host.rexPane[session.block]).rexOwner.length != 0));
    assert(other.until(() => other.host.ws.spec(other.host.rexPane[session.block]).rexOwner.length != 0));

    void both(scope bool delegate(App) @system holds, string what) @system
    {
        foreach (one; [owner, other])
            assert(one.until(() => holds(one)), what);
    }

    // Both clients show what it says and tell the user; only one is the user's keyboard.
    owner.type(session, "printf '\\033]7501;state=blocked:kind=permission:app=demo:msg=T0s/\\007'\n");
    both(one => one.host.activities.rows.length == 1
        && one.host.activities.rows[0].state == ProgramState.blocked, "blocked");
    assert(owner.host.activities.rows[0].label.canFind("demo") && owner.host.activities.rows[0].label.canFind("OK?"));
    owner.type(session, "printf '\\033]777;notify;make;done\\007'\n");
    both(one => alerts.get(one, null).canFind("make|done"), "a notification");
    assert(alerts[owner].length == 2 && alerts[other].length == 2, text(alerts.values));

    owner.type(session, "printf '\\033]52;c;aGVsbG8=\\007'\n");
    assert(owner.until(() => copies.get(owner, null) == ["hello"]));
    // 1,200,000 bytes: more than one message or one part may hold. The euro signs shift
    // the parts' ends into characters.
    owner.type(session, "{ printf '\\033]52;c;'; yes 'x€' | head -c 1200000 | base64 -w0; printf '\\007'; }\n");
    assert(owner.until(() => copies[owner].length == 2, 20.seconds), text(owner.host.surfaces.toasts));
    assert(copies[owner][1].length == 1_200_000 && copies[owner][1][0 .. 10] == "x€\nx€\n");

    // What runs in the foreground.
    owner.type(session, "cat\n");
    both(one => one.pane(session).foregroundProcessName == "cat", "the foreground process");

    // A new connection reads the same again, and nobody is told twice.
    const before = alerts[owner].length;
    assert(relay.drop(RexRelayKind.control) == 1);
    assert(owner.until(() => relay.opened(RexRelayKind.control) == 2 && owner.host.rexConnected
        && owner.host.rex.isOnline));
    cast(void) owner.until(() => false, 500.msecs); // what would come twice would come now
    assert(owner.pane(session).foregroundProcessName == "cat");
    assert(alerts[owner].length == before && copies[owner].length == 2);

    // The program ends, and its status with it.
    owner.type(session, "\x04");
    assert(other.until(() => other.pane(session) !is null && other.pane(session).foregroundProcessName != "cat"));
    owner.type(session, "exit\n");
    assert(other.until(() => other.host.activities.rows.length == 0), text(other.host.activities.rows));
    assert(copies.get(other, null).length == 0, "the other client does not have control");
}
