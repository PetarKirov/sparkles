/**
A read-only per-host Rex catalog for the global tree: one control connection
lists every session and fetches each session's view, without attaching one,
opening data streams or taking ownership of blocks.
*/
module rex_catalog;

import core.time : MonoTime, msecs;
import std.algorithm.searching : canFind;
import std.typecons : Nullable;

import sparkles.base.sync : AutoResetEvent, Mutex;
import sparkles.event_horizon.scope_ : checkCancellation;
import sparkles.rex : RexBootstrapRequest, RexClient, RexControl, RexEndpoint, RexError, RexErrorKind, RexSshDesk,
    RexEvent, RexEventDroppedPayload, RexEventOrder, RexEventScope, RexLoop, RexSessionInfo,
    RexSessionView, RexSessionViewChangedPayload, RexTask, scopeOf;
import sparkles.rex.json : decodeWire;
import sparkles.ui_app.wake : WakeSignal;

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
    /// Connect only when the user opens the host; the catalog stays empty until then.
    bool isOnDemand;
    bool takeControl = true;
}

/// One host's read-only session catalog, kept by a task on Rex's loop.
class RexCatalog
{
    RexCatalogSpec spec;
    private RexTask task;
    private Mutex updateLock;
    private WakeSignal updateSignal;
    private RexCatalogUpdate[] updates;

    this(RexCatalogSpec spec) @safe pure nothrow
    {
        this.spec = spec;
        // It works in the background, so it may not ask. It joins the SSH connection of
        // a host that the user has opened.
        this.spec.endpoint.ssh.isQuiet = true;
    }

    /// Who knows what the user has approved.
    RexSshDesk desk;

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

    /// Raises `signal` after each update from now on.
    void wakes(WakeSignal signal) @system
    {
        auto g = updateLock.guard();
        updateSignal = signal;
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
        if (updateSignal !is null)
            updateSignal.raise();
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
                reconnectToken, spec.timeoutMs, desk: desk);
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
        auto boot = c.bootstrap(args);
        if (boot.hasError)
            return boot.error.toString;

        lastError = null;
        isListed = true;
        pushKind(RexCatalogUpdateKind.connected);
        // What is known of this connection; the next one starts again.
        Known known;
        known.order.listed(boot.value.seq);
        showSessions(c, boot.value.value.sessions, known);
        for (;;)
        {
            if (known.retry <= MonoTime.currTime)
                catchUp(c, known);
            auto events = c.nextEvents(known.retry);
            if (events.hasError)
            {
                const kind = events.error.kind;
                return kind == RexErrorKind.closed || kind == RexErrorKind.transport
                    || kind == RexErrorKind.cancelled ? null : events.error.toString;
            }
            foreach (e; events.value)
                if (known.order.admit(e))
                    handleEvent(c, e, known);
        }
    }

    private static struct Known
    {
        RexEventOrder order;
        // What a failed request left unread, and when it is asked for again.
        bool[string] unread;
        bool isListUnread;
        MonoTime retry = MonoTime.max;
    }

    private void catchUp(RexControl c, ref Known known) @system
    {
        known.retry = MonoTime.max;
        if (known.isListUnread)
            refreshSessions(c, known);
        foreach (id; known.unread.keys)
            fetchView(c, id, known);
    }

    // Whether a request that failed is to be made again. What the server refuses, such
    // as the view of a session that has just ended, is not.
    private bool isForLater(RexControl c, RexError why, ref Known known) @system
    {
        if (why.kind == RexErrorKind.api || c.hasEnded)
            return false;
        known.retry = MonoTime.currTime + spec.retryDelayMs.msecs;
        return true;
    }

    private void handleEvent(RexControl c, RexEvent e, ref Known known) @system
    {
        if (e.name == "session_view_changed")
        {
            auto p = decodeWire!RexSessionViewChangedPayload(e.payload);
            const id = e.sessionId.length ? e.sessionId
                : (p.hasValue ? p.value.sessionId : null);
            if (id.length == 0)
                return;
            if (known.order.needsView(id, p.hasValue ? p.value.revision : ulong.max))
                fetchView(c, id, known);
            return;
        }
        if (e.name == "event_dropped")
        {
            auto p = decodeWire!RexEventDroppedPayload(e.payload);
            const what = p.hasValue ? scopeOf(p.value.eventType) : RexEventScope.listAndView;
            if (what == RexEventScope.list || what == RexEventScope.listAndView)
                refreshSessions(c, known);
            if (what != RexEventScope.list && p.hasValue)
                fetchView(c, p.value.sessionId, known);
            return;
        }
        if (e.name == "session_created" || e.name == "session_destroyed"
            || e.name == "session_moved" || e.name == "session_label_changed")
            refreshSessions(c, known);
    }

    private void refreshSessions(RexControl c, ref Known known) @system
    {
        auto list = c.sessionList();
        known.isListUnread = list.hasError && isForLater(c, list.error, known);
        if (list.hasError)
            return;
        known.order.listed(list.value.seq);
        showSessions(c, list.value.value, known);
    }

    private void showSessions(RexControl c, RexSessionInfo[] sessions, ref Known known) @system
    {
        foreach (id; known.order.sessions ~ known.unread.keys)
            if (!sessions.canFind!(s => s.sessionId == id))
            {
                known.order.forget(id);
                known.unread.remove(id);
            }

        RexCatalogUpdate listed;
        listed.kind = RexCatalogUpdateKind.sessions;
        listed.sessions = sessions;
        push(listed);
        foreach (s; sessions)
            if (!known.order.holds(s.sessionId))
                fetchView(c, s.sessionId, known);
    }

    private void fetchView(RexControl c, string sessionId, ref Known known) @system
    {
        if (sessionId.length == 0)
            return;
        auto now = c.sessionView(sessionId);
        known.unread.remove(sessionId);
        if (now.hasError)
        {
            if (isForLater(c, now.error, known))
                known.unread[sessionId] = true;
            return;
        }
        auto v = now.value.value;
        if (v.sessionId.length == 0)
            v.sessionId = sessionId;
        if (!known.order.viewed(sessionId, now.value.seq, v.revision))
            return;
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
