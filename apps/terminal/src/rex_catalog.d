/**
A read-only per-host Rex catalog for the global tree: one control connection
lists every session and fetches each session's view, without attaching one,
opening data streams or taking ownership of blocks.
*/
module rex_catalog;

import core.time : MonoTime, msecs;
import std.typecons : Nullable;

import sparkles.base.sync : AutoResetEvent, Mutex;
import sparkles.event_horizon.scope_ : checkCancellation;
import sparkles.rex : RexBootstrapRequest, RexClient, RexControl, RexEndpoint, RexError, RexErrorKind,
    RexEvent, RexLoop, RexSessionInfo, RexSessionView, RexSessionViewChangedPayload, RexTask,
    parseBootstrap;
import sparkles.rex.json : decodeWire;

/// What a catalog sends the frame loop.
enum RexCatalogUpdateKind : ubyte
{
    connected,
    disconnected,
    failed,
    sessions,
    view,
}

/// One update from a catalog.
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

/// One host's read-only session catalog, kept by a task on Rex's loop.
class RexCatalog
{
    RexCatalogSpec spec;
    private RexTask task;
    private Mutex updateLock;
    private RexCatalogUpdate[] updates;

    this(RexCatalogSpec spec) @safe pure nothrow
    {
        this.spec = spec;
    }

    /// Starts to connect.
    void start() @system
    {
        task = RexLoop.common.start(&browse,
            (RexError e) => pushKind(RexCatalogUpdateKind.failed, e.toString));
    }

    /// Ends the connection, which says goodbye after this has returned.
    void stop() @system
    {
        if (task !is null)
            task.cancel();
        task = null;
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

    private void browse(ref RexClient client) @system
    {
        string reconnectToken;
        string lastError;
        bool isCancelled() => checkCancellation(client.executor).hasError;

        // Each error is reported once until something else happens.
        void report(string message)
        {
            if (isCancelled || message == lastError)
                return;
            lastError = message;
            pushKind(RexCatalogUpdateKind.failed, message);
        }

        for (;;)
        {
            auto made = RexControl.connect(client, spec.endpoint, spec.label, spec.versionText,
                reconnectToken, spec.timeoutMs);
            if (made.hasError)
                report(made.error.toString);
            else
            {
                auto c = made.value;
                scope (exit)
                    c.close();
                c.timeoutMs = spec.requestTimeoutMs;
                reconnectToken = c.reconnectToken;
                bool isListed;
                if (const why = follow(c, lastError, isListed))
                    report(why);
                if (isListed && !isCancelled)
                    pushKind(RexCatalogUpdateKind.disconnected);
            }
            if (isCancelled || !spec.reconnect)
                return;
            AutoResetEvent never;
            cast(void) never.waitUntil(MonoTime.currTime + spec.retryDelayMs.msecs, true);
            if (isCancelled)
                return;
        }
    }

    // Lists what the server has and follows its events until the connection ends.
    // Returns what went wrong, or null if it only ended.
    private string follow(RexControl c, ref string lastError, out bool isListed) @system
    {
        RexBootstrapRequest args;
        args.eventScope = "session";
        args.attachSessionIds = Nullable!(string[])([]);
        auto reply = c.request("session.bootstrap", args);
        if (reply.hasError)
            return reply.error.toString;
        auto boot = parseBootstrap(reply.value.payload);
        if (boot.hasError)
            return boot.error.toString;

        lastError = null;
        isListed = true;
        pushKind(RexCatalogUpdateKind.connected);
        auto sessions = boot.value.sessions;
        RexCatalogUpdate listed;
        listed.kind = RexCatalogUpdateKind.sessions;
        listed.sessions = sessions;
        push(listed);

        ulong[string] revisions;
        foreach (s; sessions)
            fetchView(c, s.sessionId, revisions);
        for (;;)
        {
            auto events = c.nextEvents;
            if (events.hasError)
            {
                const kind = events.error.kind;
                return kind == RexErrorKind.closed || kind == RexErrorKind.transport
                    || kind == RexErrorKind.cancelled ? null : events.error.toString;
            }
            foreach (e; events.value)
                handleEvent(c, e, revisions);
        }
    }

    private void handleEvent(RexControl c, RexEvent e, ref ulong[string] revisions) @system
    {
        if (e.name == "session_view_changed")
        {
            auto p = decodeWire!RexSessionViewChangedPayload(e.payload);
            const id = e.sessionId.length ? e.sessionId
                : (p.hasValue ? p.value.sessionId : null);
            if (id.length == 0)
                return;
            const rev = p.hasValue ? p.value.revision : 0;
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
        auto list = c.sessionList();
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
        auto vr = c.sessionView(sessionId);
        if (vr.hasError)
            return;
        auto v = vr.value;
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

@("rex_catalog.reportsConnectionFailure")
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
