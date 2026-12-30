/**
A read-only per-host Rex catalog for the global tree: one control connection
lists every session and fetches each session's view, without attaching one,
opening data streams or taking ownership of blocks.
*/
module rex_catalog;

import core.atomic : atomicLoad, atomicStore;
import core.thread : Thread;
import core.time : msecs;
import std.json : JSONValue;

import sparkles.base.sync.mutex : Mutex;
import sparkles.rex : RexControl, RexEndpoint, RexErrorKind, RexEvent, RexSessionInfo,
    RexSessionView, parseBootstrap, parseSessionList, parseView, rexThreadCleanup;
import sparkles.rex.json : jsonString, jsonULong;

/// What a catalog worker sends the frame loop.
enum RexCatalogUpdateKind : ubyte
{
    connected,
    disconnected,
    failed,
    sessions,
    view,
}

/// One update from a catalog worker.
struct RexCatalogUpdate
{
    RexCatalogUpdateKind kind;
    string message;
    RexSessionInfo[] sessions;
    RexSessionView view;
}

/// The settings and identity of one catalog host.
struct RexCatalogSpec
{
    string id;
    string label;
    RexEndpoint endpoint;
    string versionText = "dev";
    int timeoutMs = 8000;
    int requestTimeoutMs = 8000;
    bool reconnect = true;
    int retryDelayMs = 3000;
    bool takeControl = true;
}

/// One host's read-only session catalog worker.
class RexCatalog
{
    RexCatalogSpec spec;
    private Thread thread;
    private shared int stopFlag;
    private Mutex updateLock;
    private RexCatalogUpdate[] updates;

    this(RexCatalogSpec spec) @safe pure nothrow
    {
        this.spec = spec;
    }

    /// Starts the control worker.
    void start() @system
    {
        thread = new Thread(&run);
        thread.isDaemon = true;
        thread.start();
    }

    /// Stops the worker and closes the connection.
    void stop() @system
    {
        atomicStore(stopFlag, 1);
        if (thread !is null)
        {
            thread.join(false);
            thread = null;
        }
    }

    /// Drains the updates collected since the last call.
    RexCatalogUpdate[] pollUpdates() @system
    {
        auto g = updateLock.guard();
        auto out_ = updates;
        updates = null;
        return out_;
    }

    private void push(RexCatalogUpdate u) @system
    {
        auto g = updateLock.guard();
        updates ~= u;
    }

    private void pushKind(RexCatalogUpdateKind kind, string message = null) @system
    {
        RexCatalogUpdate u;
        u.kind = kind;
        u.message = message;
        push(u);
    }

    private void run() @system
    {
        scope (exit) rexThreadCleanup();
        string reconnectToken;
        string lastError;
        while (atomicLoad(stopFlag) == 0)
        {
            auto ctl = RexControl.connect(spec.endpoint, spec.label, spec.versionText,
                reconnectToken, spec.timeoutMs);
            if (ctl.hasError)
            {
                const msg = ctl.error.toString;
                if (msg != lastError)
                {
                    lastError = msg;
                    pushKind(RexCatalogUpdateKind.failed, msg);
                }
                if (!spec.reconnect || !sleepUntilRetry())
                    break;
                continue;
            }
            auto c = ctl.value;
            c.timeoutMs = spec.requestTimeoutMs;
            reconnectToken = c.reconnectToken;

            JSONValue payload = JSONValue.emptyObject;
            payload["event_scope"] = JSONValue("session");
            JSONValue[] noSessions;
            payload["attach_session_ids"] = JSONValue(noSessions);
            auto reply = c.request("session.bootstrap", payload);
            if (reply.hasError)
            {
                const msg = reply.error.toString;
                if (msg != lastError)
                {
                    lastError = msg;
                    pushKind(RexCatalogUpdateKind.failed, msg);
                }
                c.close();
                if (!spec.reconnect || !sleepUntilRetry())
                    break;
                continue;
            }
            auto boot = parseBootstrap(reply.value.payload);
            if (boot.hasError)
            {
                const msg = boot.error.toString;
                if (msg != lastError)
                {
                    lastError = msg;
                    pushKind(RexCatalogUpdateKind.failed, msg);
                }
                c.close();
                if (!spec.reconnect || !sleepUntilRetry())
                    break;
                continue;
            }

            lastError = null;
            pushKind(RexCatalogUpdateKind.connected);
            auto sessions = boot.value.sessions;
            RexCatalogUpdate listed;
            listed.kind = RexCatalogUpdateKind.sessions;
            listed.sessions = sessions;
            push(listed);

            ulong[string] revisions;
            foreach (s; sessions)
            {
                if (atomicLoad(stopFlag) != 0)
                    break;
                fetchView(c, s.sessionId, revisions);
            }

            while (atomicLoad(stopFlag) == 0)
            {
                foreach (e; c.takeEvents())
                    handleEvent(c, e, revisions);
                auto ev = c.pollEvents();
                if (ev.hasError)
                {
                    if (ev.error.kind != RexErrorKind.closed
                        && ev.error.kind != RexErrorKind.transport)
                    {
                        const msg = ev.error.toString;
                        if (msg != lastError)
                        {
                            lastError = msg;
                            pushKind(RexCatalogUpdateKind.failed, msg);
                        }
                    }
                    break;
                }
                foreach (e; ev.value)
                    handleEvent(c, e, revisions);
            }
            c.close();
            if (atomicLoad(stopFlag) != 0)
                break;
            pushKind(RexCatalogUpdateKind.disconnected);
            if (!spec.reconnect || !sleepUntilRetry())
                break;
        }
    }

    private bool sleepUntilRetry() @system
    {
        int waited;
        while (waited < spec.retryDelayMs && atomicLoad(stopFlag) == 0)
        {
            Thread.sleep(50.msecs);
            waited += 50;
        }
        return atomicLoad(stopFlag) == 0;
    }

    private void handleEvent(RexControl c, RexEvent e, ref ulong[string] revisions) @system
    {
        if (e.name == "session_view_changed")
        {
            const id = e.sessionId.length ? e.sessionId
                : jsonString(e.payload, "session_id");
            if (id.length == 0)
                return;
            const rev = jsonULong(e.payload, "revision");
            auto known = id in revisions;
            if (rev > (known is null ? 0 : *known))
                fetchView(c, id, revisions);
            return;
        }
        if (e.name == "session_created" || e.name == "session_destroyed"
            || e.name == "session_moved" || e.name == "session_label_changed")
            refreshSessions(c, revisions);
    }

    private void refreshSessions(RexControl c, ref ulong[string] revisions) @system
    {
        auto r = c.request("session.list", JSONValue.emptyObject);
        if (r.hasError)
            return;
        auto list = parseSessionList(r.value.payload);
        if (list.hasError)
            return;

        auto sessions = list.value;
        string[] gone;
        foreach (id; revisions.keys)
        {
            bool found;
            foreach (s; sessions)
                if (s.sessionId == id)
                {
                    found = true;
                    break;
                }
            if (!found)
                gone ~= id;
        }
        foreach (id; gone)
            revisions.remove(id);

        RexCatalogUpdate listed;
        listed.kind = RexCatalogUpdateKind.sessions;
        listed.sessions = sessions;
        push(listed);
        foreach (s; sessions)
            if ((s.sessionId in revisions) is null)
                fetchView(c, s.sessionId, revisions);
    }

    private void fetchView(RexControl c, string sessionId, ref ulong[string] revisions) @system
    {
        if (sessionId.length == 0)
            return;
        JSONValue payload = JSONValue.emptyObject;
        payload["session_id"] = JSONValue(sessionId);
        auto r = c.request("session.view", payload);
        if (r.hasError)
            return;
        auto v = parseView(r.value.payload);
        if (v.sessionId.length == 0)
            v.sessionId = sessionId;
        if (v.sessionId.length == 0 && v.windows.length == 0)
            return;
        revisions[sessionId] = v.revision;
        RexCatalogUpdate u;
        u.kind = RexCatalogUpdateKind.view;
        u.view = v;
        push(u);
    }
}

@("rex_catalog.workerReportsConnectionFailure")
@system unittest
{
    import core.thread : Thread;
    import core.time : msecs;
    import sparkles.rex.endpoint : RexEndpoint;

    auto ep = RexEndpoint.parse("ws://127.0.0.1:1");
    assert(ep.hasValue);
    RexCatalogSpec spec;
    spec.id = "test";
    spec.label = "Test";
    spec.endpoint = ep.value;
    spec.timeoutMs = 100;
    spec.requestTimeoutMs = 100;
    spec.reconnect = false;
    auto catalog = new RexCatalog(spec);
    assert(catalog.pollUpdates().length == 0);
    catalog.start();
    bool failed;
    foreach (_; 0 .. 200)
    {
        foreach (u; catalog.pollUpdates())
            if (u.kind == RexCatalogUpdateKind.failed && u.message.length)
                failed = true;
        if (failed)
            break;
        Thread.sleep(10.msecs);
    }
    catalog.stop();
    assert(failed, "a refused endpoint reports a failure");
}
