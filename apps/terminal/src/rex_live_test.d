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
