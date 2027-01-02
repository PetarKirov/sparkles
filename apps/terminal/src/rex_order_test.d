/**
The controller's and the catalog's order of events and responses (`TRX4`), against a
mock server whose script says what comes before and after each response.
*/
module rex_order_test;

version (unittest)  :

import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm.iteration : filter, map;
import std.algorithm.searching : any, canFind, count, startsWith;
import std.array : array;
import std.conv : text;
import std.json : JSONValue, parseJSON;

import rex_catalog : RexCatalog, RexCatalogSpec, RexCatalogUpdate, RexCatalogUpdateKind;
import rex_host : RexController, RexUpdate, RexUpdateKind;
import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.mock_server : mockEvent, MockReply, MockRexServer;

/// A controller and all that it has sent.
private struct Attached
{
    MockRexServer server;
    RexController controller;
    RexUpdate[] updates;

    this(MockRexServer server) @system
    {
        this.server = server;
        controller = new RexController(RexEndpoint.parse(server.endpoint).value, "host", null, "dev", null,
            1000, 500, true, 20, false);
        controller.start();
    }

    ~this() @system
    {
        if (controller !is null)
            controller.stop();
        if (server !is null)
            server.stop();
    }

    /// Waits until the updates so far satisfy `holds`.
    bool until(scope bool delegate() @system holds) @system
    {
        for (const deadline = MonoTime.currTime + 5.seconds; MonoTime.currTime < deadline; Thread.sleep(2.msecs))
        {
            updates ~= controller.pollUpdates;
            if (holds())
                return true;
        }
        return false;
    }

    /// Waits for the event that a test sends last. A program's report is in no
    /// response, so it always comes.
    bool untilMark(string mark = "mark") @system
        => until(() => events.canFind(mark));

    string[] events() @system
        => updates.filter!(u => u.kind == RexUpdateKind.event).map!(u => u.event.name).array;

    size_t countOf(RexUpdateKind kind) @system
        => updates.count!(u => u.kind == kind);

    bool has(RexUpdateKind kind) @system => countOf(kind) != 0;
}

/// A view with one terminal, `block`.
private string viewOf(string session, ulong revision, string block) @safe
    => text(`{"revision":`, revision, `,"session_id":"`, session, `","active_window_id":"w1","windows":[{"window_id":"w1",`,
        `"focused_block_id":"`, block, `","layers":[{"layer_id":"l1","kind":"tiled","bounds":[0,0,1,1],"layout":{"block_id":"`,
        block, `"},"blocks":[{"block_id":"`, block, `","creator_name":"com.superlogical.terminal","ui":["terminal"]}]}]}]}`);

private JSONValue bootstrapOf(string session, string view) @safe
    => parseJSON(text(`{"client_id":"client:1","attach_all":{"sessions":[{"session_id":"`, session,
        `"}]},"selected_session":{"session":{"session_id":"`, session, `"},"view":`, view, `}}`));

private enum mark = `{"session_id":"s1"}`;

@("rex_order.controller.bootstrapIncludesTheEventsBeforeIt")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method != "session.bootstrap")
            return;
        // The events that the view already accounts for, the last one exactly at it.
        reply.before = [
            mockEvent(1, "block_closed", `{"block_id":"block:1"}`, "s1"),
            mockEvent(2, "block_event", `{"block_id":"block:1","name":"bell","payload":{}}`, "s1"),
            mockEvent(3, "session_destroyed", `{"session_id":"s1"}`),
        ];
        reply.seq = 3;
        reply.after = [mockEvent(4, "block_closed", `{"block_id":"block:9"}`, "s1"), mockEvent(5, "mark", mark, "s1")];
    };
    auto it = Attached(server);
    assert(it.untilMark);
    assert(it.controller.attachedSession == "s1", "an old event ended the session");
    auto closed = it.updates.filter!(u => u.kind == RexUpdateKind.blockClosed).map!(u => u.blockId).array;
    assert(closed == ["block:9"], text("closed ", closed));
    assert(it.events.canFind("block_event"), "no response includes what a program reported");
    assert(!it.events.canFind("session_destroyed"));
}

@("rex_order.controller.aRefreshAnswersTheRestOfItsBatch")
@system unittest
{
    auto server = new MockRexServer(true);
    uint views;
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.bootstrap")
            // One write each, which the client may read as one batch.
            foreach (i; 1 .. 6)
                reply.after ~= mockEvent(i, "session_view_changed", text(`{"session_id":"s1","revision":`, i + 1, "}"), "s1");
        if (method == "session.view")
        {
            ++views;
            reply.before = [mockEvent(6, "block_closed", `{"block_id":"block:1"}`, "s1")];
            reply.seq = 6;
            reply.payload = parseJSON(viewOf("s1", 7, "block:1"));
            reply.after = [mockEvent(7, "mark", mark, "s1")];
        }
    };
    auto it = Attached(server);
    assert(it.untilMark);
    assert(views == 1, text(views, " requests for one view"));
    assert(!it.has(RexUpdateKind.blockClosed), "the newer view has the block");
}

@("rex_order.controller.aRepeatedEventIsAppliedOnce")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.bootstrap")
            reply.after = [mockEvent(1, "once", mark, "s1"), mockEvent(1, "once", mark, "s1"), mockEvent(2, "mark", mark, "s1")];
    };
    auto it = Attached(server);
    assert(it.untilMark);
    assert(it.events.count("once") == 1);
}

@("rex_order.controller.aFailedRefreshIsMadeAgain")
@system unittest
{
    auto server = new MockRexServer(true);
    uint views;
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.bootstrap")
            reply.after = [mockEvent(1, "session_view_changed", `{"session_id":"s1","revision":5}`, "s1")];
        if (method != "session.view")
            return;
        reply.isWithheld = ++views == 1; // the request times out
        reply.before = views == 1 ? [mockEvent(2, "block_closed", `{"block_id":"block:1"}`, "s1")] : null;
        reply.seq = 2;
        reply.payload = parseJSON(viewOf("s1", 5, "block:2"));
    };
    auto it = Attached(server);
    assert(it.until(() => it.updates.any!(u => u.kind == RexUpdateKind.view
        && u.view.blocks.any!(b => b.blockId == "block:2"))), "the view that did not come was given up");
    // The request failed, so nothing stood for the event that came meanwhile.
    assert(it.updates.any!(u => u.kind == RexUpdateKind.blockClosed && u.blockId == "block:1"));
}

@("rex_order.controller.aDroppedEventIsFetched")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.bootstrap")
            reply.after = [mockEvent(1, "event_dropped",
                `{"event_type":"session_view_changed","session_id":"s1","size":9999999}`)];
        reply.seq = method == "session.view" ? 1 : 0;
        if (method == "session.view")
            reply.payload = parseJSON(viewOf("s1", 8, "block:3"));
    };
    auto it = Attached(server);
    assert(it.until(() => it.updates.any!(u => u.kind == RexUpdateKind.view && u.view.revision == 8)));
}

@("rex_order.controller.aListStandsForTheEndOfASession")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method != "session.list")
            return;
        reply.before = [mockEvent(1, "session_destroyed", `{"session_id":"s1"}`)];
        reply.seq = 1;
        reply.payload = parseJSON(`{"sessions":null}`);
    };
    auto it = Attached(server);
    assert(it.until(() => it.has(RexUpdateKind.bootstrap)));
    it.controller.listSessions();
    assert(it.until(() => it.has(RexUpdateKind.sessionGone)));
    assert(it.controller.attachedSession is null);
}

@("rex_order.controller.switchingSessionsLeavesTheOldOne")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue payload, ref MockReply reply) {
        if (method == "session.attach")
        {
            reply.seq = 7;
            // Old news of both sessions, then an event of the one that was left.
            reply.before = [
                mockEvent(6, "session_view_changed", `{"session_id":"s1","revision":90}`, "s1"),
                mockEvent(7, "block_closed", `{"block_id":"block:2"}`, "s2"),
            ];
            reply.payload = parseJSON(`{"client_id":"client:1","view":` ~ viewOf("s2", 3, "block:2") ~ "}");
            reply.after = [mockEvent(8, "session_destroyed", `{"session_id":"s1"}`), mockEvent(9, "mark", mark, "s2")];
        }
        if (method == "session.view")
            assert(payload["session_id"].str == "s2", "a session that is not shown was read");
    };
    auto it = Attached(server);
    assert(it.until(() => it.has(RexUpdateKind.bootstrap)));
    it.controller.attachSession("s2");
    assert(it.untilMark);
    assert(it.controller.attachedSession == "s2" && it.controller.currentView.revision == 3);
    assert(!it.has(RexUpdateKind.sessionGone) && !it.has(RexUpdateKind.blockClosed));
    auto asked = server.requestRecords;
    assert(asked.canFind!(r => r == `session.detach {"session_id":"s1"}`), text(asked));
    // Input that was typed into a pane of the old session goes nowhere.
    it.controller.sendInput("block:1", cast(const(ubyte)[]) "lost");
    it.controller.sendInput("block:2", cast(const(ubyte)[]) "kept");
    assert(it.until(() => server.requestRecords.any!(r => r.canFind("kept"))));
    assert(!server.requestRecords.any!(r => r.canFind("lost")));
}

@("rex_order.controller.aRefusedSwitchKeepsTheSession")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.attach")
            reply.errorCode = "session_not_found";
    };
    auto it = Attached(server);
    assert(it.until(() => it.has(RexUpdateKind.bootstrap)));
    it.controller.attachSession("s9");
    assert(it.until(() => it.has(RexUpdateKind.notice)));
    assert(it.controller.attachedSession == "s1" && !it.has(RexUpdateKind.failed));
}

@("rex_order.controller.aReconnectStartsANewOrder")
@system unittest
{
    auto server = new MockRexServer(true);
    uint connections;
    server.script = (string method, JSONValue payload, ref MockReply reply) {
        if (method != "session.bootstrap")
            return;
        switch (++connections)
        {
            case 1:
                reply.seq = 500;
                reply.payload = bootstrapOf("s1", viewOf("s1", 40, "block:1"));
                reply.after = [mockEvent(501, "first", mark, "s1")];
                break;
            case 2:
                // A server that started again: lower numbers, a lower revision.
                assert(payload["preferred_session_id"].str == "s1");
                reply.seq = 1;
                reply.payload = bootstrapOf("s1", viewOf("s1", 2, "block:1"));
                reply.after = [mockEvent(1, "stale", mark, "s1"),
                    mockEvent(2, "block_closed", `{"block_id":"block:1"}`, "s1"), mockEvent(3, "second", mark, "s1")];
                break;
            default:
                // The sessions are gone.
                reply.payload = parseJSON(`{"client_id":"client:1","attach_all":{"sessions":null},"selected_session":null}`);
                reply.after = [mockEvent(1, "third", mark)];
        }
    };
    auto it = Attached(server);
    assert(it.untilMark("first"));
    server.dropControl();
    assert(it.untilMark("second"), "the new connection's events were taken for old ones");
    assert(it.controller.currentView.revision == 2);
    assert(it.updates.any!(u => u.kind == RexUpdateKind.blockClosed && u.blockId == "block:1"));
    server.dropControl();
    assert(it.untilMark("third"));
    assert(it.has(RexUpdateKind.sessionGone) && it.controller.attachedSession is null);
    // Each connection offers the token of the one before.
    assert(server.reconnectTokens[0 .. 3] == [null, "reconnect-1", "reconnect-2"], text(server.reconnectTokens));
}

/// A catalog and all that it has sent.
private struct Listed
{
    MockRexServer server;
    RexCatalog catalog;
    RexCatalogUpdate[] updates;

    this(MockRexServer server) @system
    {
        this.server = server;
        RexCatalogSpec spec = {id: "host", endpoint: RexEndpoint.parse(server.endpoint).value,
            timeoutMs: 1000, requestTimeoutMs: 300, retryDelayMs: 20};
        catalog = new RexCatalog(spec);
        catalog.start();
    }

    ~this() @system
    {
        if (catalog !is null)
            catalog.stop();
        if (server !is null)
            server.stop();
    }

    bool until(scope bool delegate() @system holds) @system
    {
        for (const deadline = MonoTime.currTime + 5.seconds; MonoTime.currTime < deadline; Thread.sleep(2.msecs))
        {
            updates ~= catalog.pollUpdates;
            if (holds())
                return true;
        }
        return false;
    }

    string[] lists() @system
        => updates.filter!(u => u.kind == RexCatalogUpdateKind.sessions)
            .map!(u => text(u.sessions.map!(s => s.sessionId))).array;

    string[] views() @system
        => updates.filter!(u => u.kind == RexCatalogUpdateKind.view)
            .map!(u => text(u.view.sessionId, "@", u.view.revision)).array;
}

@("rex_order.catalog.readsEachChangeOnce")
@system unittest
{
    auto server = new MockRexServer(true);
    uint lists;
    server.script = (string method, JSONValue payload, ref MockReply reply) {
        switch (method)
        {
            case "session.bootstrap":
                reply.payload = parseJSON(`{"client_id":"c","attach_all":{"sessions":[{"session_id":"s1"}]},"selected_session":null}`);
                // The view that is asked for now includes the first, and the list both others.
                reply.after = [
                    mockEvent(1, "session_view_changed", `{"session_id":"s1","revision":4}`, "s1"),
                    mockEvent(2, "session_created", `{"session":{"session_id":"s2"}}`),
                    mockEvent(3, "session_moved", `{"session_id":"s2"}`),
                ];
                break;
            case "session.view":
                const id = payload["session_id"].str;
                reply.seq = id == "s1" ? 1 : 3;
                reply.payload = parseJSON(viewOf(id, 4, "block:" ~ id));
                if (id == "s2")
                    reply.after = [mockEvent(4, "session_destroyed", `{"session_id":"s1"}`)];
                break;
            case "session.list":
                reply.seq = ++lists == 1 ? 3 : 4;
                reply.payload = parseJSON(lists == 1
                    ? `{"sessions":[{"session_id":"s1"},{"session_id":"s2"}]}` : `{"sessions":[{"session_id":"s2"}]}`);
                break;
            default:
                assert(false, "a catalog called " ~ method);
        }
    };
    auto it = Listed(server);
    assert(it.until(() => it.lists.length == 3), text(it.lists));
    assert(it.lists == [`["s1"]`, `["s1", "s2"]`, `["s2"]`], text(it.lists));
    assert(it.views == ["s1@4", "s2@4"], text(it.views));
}

@("rex_order.catalog.readsAgainWhatFailed")
@system unittest
{
    auto server = new MockRexServer(true);
    uint views, lists;
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.bootstrap")
            reply.payload = parseJSON(`{"client_id":"c","attach_all":{"sessions":[{"session_id":"s1"}]},"selected_session":null}`);
        if (method == "session.view")
        {
            reply.isWithheld = ++views == 1;
            reply.payload = parseJSON(viewOf("s1", views, "block:1"));
            if (views == 2)
                reply.after = [mockEvent(1, "session_created", `{"session":{"session_id":"s2"}}`)];
        }
        if (method == "session.list")
        {
            reply.isWithheld = ++lists == 1;
            reply.payload = parseJSON(`{"sessions":[{"session_id":"s1"}]}`);
        }
    };
    auto it = Listed(server);
    assert(it.until(() => it.views.length == 1 && it.lists.length == 2), text(it.views, it.lists));
    assert(lists == 2);
}

@("rex_order.catalog.aReconnectReadsEverythingAgain")
@system unittest
{
    auto server = new MockRexServer(true);
    uint connections;
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.bootstrap")
        {
            reply.seq = ++connections == 1 ? 900 : 0;
            reply.payload = parseJSON(connections == 1
                ? `{"client_id":"c","attach_all":{"sessions":[{"session_id":"s1"}]},"selected_session":null}`
                : connections == 2
                ? `{"client_id":"c","attach_all":{"sessions":[{"session_id":"s2"}]},"selected_session":null}`
                : `{"client_id":"c","attach_all":{"sessions":null},"selected_session":null}`);
        }
        if (method == "session.view")
            reply.payload = parseJSON(connections == 1 ? viewOf("s1", 70, "b1") : viewOf("s2", 1, "b2"));
    };
    auto it = Listed(server);
    assert(it.until(() => it.views == ["s1@70"]));
    server.dropControl();
    assert(it.until(() => it.views == ["s1@70", "s2@1"]), text(it.views));
    server.dropControl();
    assert(it.until(() => it.lists == [`["s1"]`, `["s2"]`, `[]`]), text(it.lists));
}
