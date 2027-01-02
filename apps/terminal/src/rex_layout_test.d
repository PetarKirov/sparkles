/**
The controller's layout commands (`TRX8`), against a mock server whose script answers them.
*/
module rex_layout_test;

version (unittest)  :

import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm.iteration : filter, map;
import std.algorithm.searching : any, canFind, count, startsWith;
import std.array : array;
import std.conv : text;
import std.json : JSONValue, parseJSON;

import rex_host : RexController, RexSide, RexUpdate, RexUpdateKind;
import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.mock_server : MockReply, MockRexServer;

private struct Connected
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
        assert(until(() => has(RexUpdateKind.bootstrap) && controller.isOnline));
    }

    ~this() @system
    {
        if (controller !is null)
            controller.stop();
        if (server !is null)
            server.stop();
    }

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

    bool has(RexUpdateKind kind) @system => updates.any!(u => u.kind == kind);

    bool isDone(ulong serial) @system
        => updates.any!(u => u.kind == RexUpdateKind.layoutDone && u.serial == serial);

    /// What the server was asked of `method`.
    string[] asked(string method) @system
        => server.requestRecords.filter!(r => r.startsWith(method ~ " ")).map!(r => r[method.length + 1 .. $]).array;
}

@("rex_layout.controller.eachCommandCallsItsMethod")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method.canFind("session.") && !["session.bootstrap", "session.list", "session.view"].canFind(method))
            reply.payload = JSONValue.emptyObject;
    };
    auto it = Connected(server);
    auto c = it.controller;
    cast(void) c.resizeSplit("block:1", "block:2", true, 0.25);
    cast(void) c.resizeLayer("layer:1", [0.1, 0.2, 0.3, 0.4]);
    cast(void) c.moveBlock("block:1", "block:2", RexSide.left);
    cast(void) c.moveBlock("block:1", "block:2", RexSide.below);
    cast(void) c.moveWindow("window:1", "window:2");
    cast(void) c.moveWindow("window:1", null);
    cast(void) c.floatBlock("block:1", [0, 0, 0.5, 1]);
    cast(void) c.restoreLayer("layer:1");
    cast(void) c.renameBlock("block:1", "a \"name\"");
    c.splitRunning("block:1", "echo 'a b' | cat", "/srv");
    const last = c.renameWindow("window:1", "");
    assert(it.until(() => it.isDone(last)));
    assert(!it.has(RexUpdateKind.notice));

    const session = c.attachedSession;
    void sent(string method, string[] payloads...)
    {
        auto found = it.asked(method);
        assert(found.length == payloads.length, text(method, found));
        foreach (i, p; payloads)
        {
            auto want = parseJSON(p);
            want["session_id"] = session;
            assert(parseJSON(found[i]) == want, text(method, " ", found[i]));
        }
    }

    sent("session.resize_pane",
        `{"direction":"vertical","before_block_id":"block:1","after_block_id":"block:2","ratio":0.25}`);
    sent("session.resize_layer", `{"layer_id":"layer:1","bounds":[0.1,0.2,0.3,0.4]}`);
    sent("session.move_block",
        `{"block_id":"block:1","anchor_block_id":"block:2","direction":"horizontal","side":"before"}`,
        `{"block_id":"block:1","anchor_block_id":"block:2","direction":"vertical","side":"after"}`);
    sent("session.move_window", `{"window_id":"window:1","before_window_id":"window:2"}`, `{"window_id":"window:1"}`);
    auto floated = parseJSON(it.asked("session.float_block")[0])["bounds"].array;
    assert(floated.length == 4);
    sent("session.set_layer_state", `{"layer_id":"layer:1","state":"normal","focus":true}`);
    sent("session.set_block_label", `{"block_id":"block:1","label":"a \"name\""}`);
    sent("session.set_window_label", `{"window_id":"window:1","label":""}`);
    sent("session.new_split", `{"anchor_id":"block:1","direction":"vertical","side":"after","focus":true,`
        ~ `"layout":{"block":{"flavor":"com.superlogical.terminal.shell",`
        ~ `"options":{"command":["/bin/sh","-c","echo 'a b' | cat"],"cwd":"/srv"}}}}`);
}

@("rex_layout.controller.ofManyMovesOnlyTheLastIsSent")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.resize_pane" || method == "session.resize_layer")
        {
            Thread.sleep(50.msecs); // the next ones gather behind the first
            reply.payload = JSONValue.emptyObject;
        }
    };
    auto it = Connected(server);
    ulong last, layer;
    foreach (i; 1 .. 100)
    {
        last = it.controller.resizeSplit("block:1", "block:2", false, i / 100.0);
        layer = it.controller.resizeLayer("layer:1", [0, 0, i / 100.0, 1]);
    }
    const other = it.controller.resizeSplit("block:2", "block:3", false, 0.5);
    assert(it.until(() => it.isDone(last) && it.isDone(layer) && it.isDone(other)));
    auto asked = it.asked("session.resize_pane");
    assert(asked.length <= 6, text(asked.length, " requests for 100 moves"));
    assert(parseJSON(asked[$ - 2])["ratio"].get!double == 0.99 && asked[$ - 1].canFind("block:3"),
        text("the final position is sent: ", asked));
    assert(parseJSON(it.asked("session.resize_layer")[$ - 1])["bounds"][2].get!double == 0.99);
}

@("rex_layout.controller.aRefusalShowsTheServersLayoutAgain")
@system unittest
{
    auto server = new MockRexServer(true);
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.resize_pane")
            reply.errorCode = "not_found";
    };
    auto it = Connected(server);
    const serial = it.controller.resizeSplit("block:1", "block:gone", false, 0.5);
    assert(it.until(() => it.isDone(serial) && it.has(RexUpdateKind.notice)));
    assert(it.until(() => it.updates[$ - 1].kind == RexUpdateKind.view), "the view comes after the answer");
    assert(it.controller.isOnline, "a refusal ends nothing");
}

@("rex_layout.controller.nothingWaitsForTheNextConnection")
@system unittest
{
    auto server = new MockRexServer(true);
    bool isHeld = true;
    server.script = (string method, JSONValue _, ref MockReply reply) {
        if (method == "session.move_block" && isHeld)
            reply.isWithheld = true;
        else if (method.startsWith("session.move"))
            reply.payload = JSONValue.emptyObject;
    };
    auto it = Connected(server);
    cast(void) it.controller.moveBlock("block:1", "block:2", RexSide.left);
    assert(it.until(() => it.asked("session.move_block").length == 1));
    // Queued behind a request that the lost connection will never answer.
    cast(void) it.controller.moveWindow("window:1", "window:2");
    const connects = it.updates.count!(u => u.kind == RexUpdateKind.bootstrap);
    isHeld = false;
    server.dropControl();
    assert(it.until(() => it.updates.count!(u => u.kind == RexUpdateKind.bootstrap) > connects
        && it.controller.isOnline));
    const after = it.controller.moveBlock("block:3", "block:4", RexSide.right);
    assert(it.until(() => it.isDone(after)));
    assert(it.asked("session.move_window").length == 0, "the layout it was meant for may be gone");

    it.controller.stop();
    assert(it.controller.moveWindow("window:1", null) == 0, "nothing is queued without a connection");
    it.updates ~= it.controller.pollUpdates;
    assert(it.updates.any!(u => u.kind == RexUpdateKind.notice && u.message.canFind("not connected")));
}
