/**
Which events a response already includes (`TRX4`).

Each event of a control connection has a sequence number, and each response names the
last event that was queued when its request started. A response therefore stands for
the events up to that number, but only for what it reports: a session's view says
nothing about another session, and no view holds a program's notification.
$(LREF RexEventOrder) keeps that per connection, list and session, so that the
controller and the catalog follow the same rules.

A sequence number is not a view's revision. The sequence counts a connection's events
and starts again with the next connection; the revision counts a session's changes, for
every client.
*/
module sparkles.rex.order;

import sparkles.rex.control : RexEvent;

/// What an event changes, and so which response can include it.
enum RexEventScope : ubyte
{
    none,    /// in no response: it has to be applied
    list,    /// `session.list` reports it
    view,    /// `session.view` reports it
    listAndView, /// both do
}

/// What a response to a request for `name`'s state would include.
RexEventScope scopeOf(scope const(char)[] name) @safe pure nothrow @nogc
{
    switch (name)
    {
        case "session_created":
        case "session_moved":
        case "session_destroyed":
            return RexEventScope.list;
        case "session_label_changed":
            return RexEventScope.listAndView;
        case "session_view_changed":
        case "active_window_changed":
        case "window_created":
        case "window_closed":
        case "window_label_changed":
        case "block_created":
        case "block_closed":
        case "block_owner_changed":
        case "block_availability_changed":
            return RexEventScope.view;
        default:
            return RexEventScope.none;
    }
}

/**
The order of one control connection's events and responses.

Make a new one, or $(LREF reset) it, for each connection. Call $(LREF listed) and
$(LREF viewed) for a response that was decoded, when it is applied, and ask
$(LREF admit) for each event in the order of arrival, just before it is applied: a
request made for one event may have answered the events behind it.
*/
struct RexEventOrder
{
    private static struct Held
    {
        ulong seq, revision;
    }

    private ulong _seen; // the last event that was admitted or skipped
    private ulong _listSeq;
    private Held[string] _views;

@safe:

    /// Forgets everything: another connection counts from 1 again, and a server that was
    /// restarted may have other revisions.
    void reset() pure nothrow
    {
        this = RexEventOrder.init;
    }

    /// A session list was applied that includes the events up to `seq`.
    void listed(ulong seq) pure nothrow @nogc
    {
        if (seq > _listSeq)
            _listSeq = seq;
    }

    /**
    A view of `session` has come that includes the events up to `seq`. Whether it is
    news: a view of the revision that is held, or an older one, is not to be applied.
    */
    bool viewed(string session, ulong seq, ulong revision) pure nothrow
    {
        auto held = session in _views;
        if (held is null)
        {
            _views[session] = Held(seq, revision);
            return true;
        }
        // An older view lacks what the held one was told by its own response.
        if (revision < held.revision)
            return false;
        if (seq > held.seq)
            held.seq = seq;
        const isNews = revision > held.revision;
        held.revision = revision;
        return isNews;
    }

    /// Whether the view of `session` has to be fetched for a change to `revision`.
    bool needsView(scope const(char)[] session, ulong revision) const pure nothrow @nogc
    {
        auto held = session in _views;
        return held is null || revision > held.revision;
    }

    /// Whether a view of `session` is held.
    bool holds(scope const(char)[] session) const pure nothrow @nogc => (session in _views) !is null;

    /// Drops what is known about `session`, whose next view is news whatever it says.
    void forget(scope const(char)[] session) pure nothrow
    {
        // The key that the table has, since `session` may be borrowed.
        foreach (key; _views.byKey)
            if (key == session)
            {
                _views.remove(key);
                return;
            }
    }

    /// The sessions whose views are held.
    string[] sessions() const pure nothrow
    {
        string[] all;
        foreach (key; _views.byKey)
            all ~= key;
        return all;
    }

    /// Whether `event` is to be applied: it comes once, and no response included it. An
    /// event without a number always is.
    bool admit(in RexEvent event) pure nothrow @nogc
    {
        if (event.seq == 0)
            return true;
        if (event.seq <= _seen)
            return false;
        _seen = event.seq;
        final switch (scopeOf(event.name))
        {
            case RexEventScope.none:
                return true;
            case RexEventScope.list:
                return event.seq > _listSeq;
            case RexEventScope.view:
                return event.seq > viewSeq(event.sessionId);
            case RexEventScope.listAndView:
                // Each tells only its own reader.
                return event.seq > _listSeq || event.seq > viewSeq(event.sessionId);
        }
    }

    /// The sequence that the held view of `session` includes, or 0.
    ulong viewSeq(scope const(char)[] session) const pure nothrow @nogc
    {
        auto held = session in _views;
        return held is null ? 0 : held.seq;
    }
}

version (unittest)
private RexEvent event(ulong seq, string name, string session = "s1") @safe pure nothrow @nogc
    => RexEvent(seq, session, name);

@("rex.order.aResponseIncludesEventsUpToItsSequence")
@safe pure nothrow unittest
{
    RexEventOrder order;
    assert(order.viewed("s1", 5, 10));
    assert(!order.admit(event(4, "block_closed")), "before");
    assert(!order.admit(event(5, "block_closed")), "exactly at");
    assert(order.admit(event(6, "block_closed")), "after");
    assert(!order.admit(event(6, "block_closed")), "a second time");
}

@("rex.order.aViewSpeaksForItsSessionAndForNothingElse")
@safe pure nothrow unittest
{
    RexEventOrder order;
    assert(order.viewed("s1", 9, 1));
    assert(order.admit(event(1, "block_closed", "s2")), "another session");
    assert(order.admit(event(2, "session_destroyed", "s1")), "a view does not list sessions");
    assert(order.admit(event(3, "block_event", "s1")), "no response holds what a program reported");
    assert(order.admit(event(4, "something_new", "s1")));
    assert(!order.admit(event(5, "window_closed", "s1")));
    order.listed(7);
    assert(!order.admit(event(6, "session_moved", "s2")));
    assert(!order.admit(event(7, "session_label_changed", "s1")), "both the list and the view have it");
    assert(order.admit(event(8, "session_label_changed", "s1")), "the list does not");
    assert(order.admit(event(10, "session_created", "s3")));
}

@("rex.order.onlyALaterRevisionIsNews")
@safe pure nothrow unittest
{
    RexEventOrder order;
    assert(order.needsView("s1", 0));
    assert(order.viewed("s1", 3, 10));
    assert(!order.needsView("s1", 10) && !order.needsView("s1", 9) && order.needsView("s1", 11));
    assert(!order.viewed("s1", 8, 10), "the same view, asked for later");
    assert(!order.admit(event(8, "block_closed")), "which still includes more events");
    assert(!order.viewed("s1", 20, 9), "a view that was overtaken");
    assert(order.admit(event(9, "block_closed")), "an old view must not hide an event");
    assert(order.viewed("s1", 21, 11));
}

@("rex.order.aNewConnectionStartsAgain")
@safe pure nothrow unittest
{
    RexEventOrder order;
    assert(order.viewed("s1", 900, 50));
    order.listed(900);
    assert(!order.admit(event(1, "block_closed")));
    order.reset();
    assert(order.viewed("s1", 0, 3), "a lower revision is news now");
    assert(order.admit(event(1, "block_closed")));
    assert(order.admit(event(2, "session_moved")));
    order.forget("s1");
    assert(!order.holds("s1") && order.sessions.length == 0);
}
