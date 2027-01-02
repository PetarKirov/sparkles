/**
The workspace with a Rex server behind SSH (`TRX2`): a disposable `sshd`, and behind it
the mock server or, where there is one, a real server.
*/
module rex_ssh_test;

version (linux)  :
version (unittest)  :

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.searching : canFind;
import std.file : mkdir;

import rex_catalog : RexCatalogSpec;
import rex_setup : retireRexHosts;
import settings : RexHostConfig, TerminalConfig;
import sparkles.input.events : Key, KeyEvent;
import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.live_server : LiveRexServer;
import sparkles.rex.mock_server : MockRexServer;
import sparkles.rex.ssh : RexSecretStore;
import sparkles.rex.ssh_server : TestSshServer;
import sparkles.terminal_view.component : TerminalViewOptions;
import sparkles.test_runner.skip : skipTest;
import sparkles.ui_app.wake : WakeSignal;
import ssh_prompts : SshHostKeyPrompt, SshSecretPrompt;
import workspace : PaneSpec;
import workspace_host : SignalledHost, WorkspaceHost;

private final class Remote
{
    TestSshServer ssh;
    MockRexServer mock;
    WorkspaceHost* host;
    SignalledHost h;
    RexCatalogSpec spec;
    string[] pins;

    /// `runtime` is where a real server has its socket; without one the mock server runs.
    this(string key, string runtime = null, bool isOnDemand = false) @system
    {
        if (!TestSshServer.isAvailable)
            skipTest(TestSshServer.skipReason);
        ssh = new TestSshServer(runtime);
        scope (failure)
            stop();
        if (!runtime.length)
        {
            mkdir(ssh.file("run/rex"));
            mock = new MockRexServer(true, ssh.file("run/rex/server.sock"));
        }
        host = new WorkspaceHost;
        host.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
        host.onRexHostKey = (string id, string key) { pins ~= id ~ " " ~ key; };
        host.rexDesk.linger = Duration.zero;
        h = SignalledHost(new WakeSignal);
        spec.id = "box";
        spec.label = "Box";
        spec.endpoint = RexEndpoint.parse(ssh.endpoint).value;
        spec.endpoint.ssh.config = "none";
        spec.endpoint.ssh.hostId = "box";
        spec.endpoint.ssh.label = "Box";
        spec.endpoint.ssh.key = ssh.file(key);
        spec.timeoutMs = spec.requestTimeoutMs = 5000;
        spec.retryDelayMs = 20;
        spec.isOnDemand = isOnDemand;
        host.syncRexCatalogs([spec]);
    }

    void stop() @system
    {
        if (host !is null)
        {
            host.stopRexCatalogs();
            if (host.rex !is null)
                host.rex.stop();
            cast(void) host.pool.closeAll();
        }
        if (mock !is null)
            mock.stop();
        if (ssh !is null)
            ssh.stop();
    }

    /// As picking the host in the tree does.
    void open() @system => host.attachRexHost("box", null, null, null);

    bool until(scope bool delegate() @system holds) @system
    {
        for (const deadline = MonoTime.currTime + 10.seconds; MonoTime.currTime < deadline; Thread.sleep(2.msecs))
        {
            host.pollRex(h);
            if (holds())
                return true;
        }
        return false;
    }

    T shown(T)() @system
    {
        foreach (s; host.surfaces.stack)
            if (auto found = cast(T) s)
                return found;
        return null;
    }

    void trust() @system
    {
        assert(until(() => shown!SshHostKeyPrompt !is null), host.rexLastError);
        host.surfaces.confirm();
        assert(shown!SshHostKeyPrompt !is null, "Enter alone approved the key");
        foreach (c; "yes")
            cast(void) host.surfaces.key(KeyEvent(Key.char_, c));
        host.surfaces.confirm();
    }
}

@("rex_ssh.openingAHostAsksOnceAndSharesTheLogin")
@system unittest
{
    auto it = new Remote("locked");
    scope (exit)
        it.stop();
    // The catalog does not ask by itself.
    assert(it.until(() => it.host.rexCatalogs[0].error.length > 0));
    assert(it.host.rexCatalogs[0].error.canFind("SSH needs an answer") && it.host.surfaces.stack.length == 0);

    it.open();
    it.trust();
    assert(it.pins == ["box " ~ it.ssh.fingerprint("host")]);
    assert(it.until(() => it.shown!SshSecretPrompt !is null), it.host.rexLastError);
    cast(void) it.host.surfaces.paste("open sesame");
    it.host.surfaces.confirm();
    assert(it.until(() => it.host.rexPane.length == 1), it.host.rexLastError);
    assert(it.until(() => it.host.rexCatalogs[0].connected), "the catalog joins the connection");
    assert(it.host.surfaces.stack.length == 0 && it.ssh.logins == 1);

    // The machine goes away and comes back; what was approved still holds.
    it.ssh.halt();
    assert(it.until(() => !it.host.rexConnected));
    it.ssh.resume();
    assert(it.until(() => it.shown!SshSecretPrompt !is null), it.host.rexLastError);
    assert(it.shown!SshHostKeyPrompt is null);
}

@("rex_ssh.aNoEndsTheAttempts")
@system unittest
{
    auto it = new Remote("client");
    scope (exit)
        it.stop();
    it.open();
    assert(it.until(() => it.shown!SshHostKeyPrompt !is null));
    it.host.surfaces.cancel();
    assert(it.until(() => it.host.rexLastError.canFind("was not approved")), it.host.rexLastError);
    // With a retry every 20 ms it would be back by now.
    const start = MonoTime.currTime;
    assert(it.until(() => MonoTime.currTime - start > 300.msecs) && it.shown!SshHostKeyPrompt is null);
    assert(it.pins.length == 0 && it.ssh.logins == 0);

    // Opening the host again is a new question, and detaching takes it back.
    it.open();
    assert(it.until(() => it.shown!SshHostKeyPrompt !is null));
    it.host.detachRex();
    assert(it.until(() => it.host.surfaces.stack.length == 0), "the question stays");
}

@("rex_ssh.aHostOnDemandWaitsForTheUser")
@system unittest
{
    auto it = new Remote("client", null, isOnDemand: true);
    scope (exit)
        it.stop();
    const start = MonoTime.currTime;
    assert(it.until(() => MonoTime.currTime - start > 200.msecs));
    assert(!it.host.rexCatalogs[0].connected && !it.host.rexCatalogs[0].error.length);
    it.open();
    it.trust();
    assert(it.until(() => it.host.rexPane.length == 1), it.host.rexLastError);
}

@("rex_ssh.editedAndRemovedHostsAreForgotten")
@system unittest
{
    static final class Store : RexSecretStore
    {
        string[] forgotten;
        string find(string, string, bool) @system => null;
        string save(string, string, string) @system => null;
        void forget(string hostId) @system { forgotten ~= hostId; }
    }

    auto it = new Remote("client");
    scope (exit)
        it.stop();
    auto store = new Store;
    it.host.rexDesk.store = store;
    TerminalConfig cfg;
    RexHostConfig box = {id: "box", endpoint: it.ssh.endpoint}, other = {id: "other", endpoint: "ssh://other"};
    cfg.rex.hosts = [box, other];
    retireRexHosts(it.host.knownRexHosts, cfg, it.host.rexDesk);
    it.open();
    it.trust();
    assert(it.until(() => it.host.rexPane.length == 1), it.host.rexLastError);

    bool asksAgain()
    {
        it.host.detachRex();
        it.host.stopRexCatalogs();
        assert(it.until(() => it.ssh.connections == 0));
        it.host.syncRexCatalogs([it.spec]);
        it.open();
        assert(it.until(() => it.host.rexPane.length == 1 || it.shown!SshHostKeyPrompt !is null));
        return it.shown!SshHostKeyPrompt !is null;
    }

    // Saving the approved key as the pin is no change.
    cfg.rex.hosts[0].sshHostKey = it.ssh.fingerprint("host");
    retireRexHosts(it.host.knownRexHosts, cfg, it.host.rexDesk);
    assert(!asksAgain && store.forgotten.length == 0);
    // Clearing it is, and so is removing the host.
    cfg.rex.hosts = [box];
    retireRexHosts(it.host.knownRexHosts, cfg, it.host.rexDesk);
    assert(store.forgotten == ["other"]);
    assert(asksAgain);
}

@("rex_live.ssh.aRealServerBehindSsh")
@system unittest
{
    import std.path : buildPath, dirName;

    if (!LiveRexServer.isAvailable)
        skipTest(LiveRexServer.skipReason);
    auto server = LiveRexServer.start;
    scope (exit)
        server.stop();
    auto session = server.makeSession("distant");
    // `<runtime>/rex/server.sock`: the host finds the default socket itself.
    auto it = new Remote("client", server.socketPath.dirName.dirName);
    scope (exit)
        it.stop();
    it.open();
    it.trust();
    assert(it.until(() => it.host.rexPane.length == 1), it.host.rexLastError);
    string screen()
    {
        auto tv = it.host.pool.byId(it.host.rexPane[session.block]);
        if (tv.opts.remote && tv.s.terminal is null)
            tv.openRemote(80, 24, 8, 16);
        return tv.screenText;
    }

    it.host.rexBridges[it.host.rexPane[session.block]].send(cast(const(ubyte)[]) "echo over-$((40+2))\r");
    assert(it.until(() => screen.canFind("over-42")), screen);
    assert(it.ssh.logins == 1, "the control connection, the terminal and the catalog share a login");
}
