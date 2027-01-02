/**
What the programs of a Rex server's panes report (`TRX9`), from a mock server's events to
the workspace: activity, notifications and copied texts.
*/
module rex_report_test;

version (unittest)  :

import core.thread : Thread;
import core.time : MonoTime, msecs, seconds;
import std.algorithm.iteration : filter, map;
import std.algorithm.searching : canFind, startsWith;
import std.array : array, replicate;
import std.conv : text;
import std.json : JSONValue, parseJSON;

import rex_host : RexController;
import settings : ProgramStatusConfig;
import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.mock_server : mockEvent, MockReply, MockRexServer;
import sparkles.rex.terminal : rexMaxCopy;
import sparkles.terminal_view.component : TerminalView, TerminalViewOptions;
import sparkles.terminal_view.notification_log : NotificationRoute;
import sparkles.terminal_view.osc_scan : Notification;
import sparkles.terminal_view.program_status : ProgramState;
import sparkles.ui_app.wake : WakeSignal;
import workspace : PaneSpec;
import workspace_host : SignalledHost, WorkspaceHost;

private enum terminalMethod = "com.superlogical.terminal.";

/// The workspace with a mock server whose session has two panes, `block:1` owned by this
/// client and `block:2` by `owner`.
private struct Shown
{
    MockRexServer server;
    WorkspaceHost* host;
    SignalledHost h;
    string[] copies, alerts;
    private ulong seq = 100;

    this(void delegate(string, JSONValue, ref MockReply) @system answer, string owner = null) @system
    {
        server = new MockRexServer(true);
        server.script = (string method, JSONValue payload, ref MockReply reply) {
            if (method == "session.bootstrap")
                reply.payload = parseJSON(text(`{"client_id":"client:1","attach_all":{"sessions":[{"session_id":"s1"}]},`,
                    `"selected_session":{"session":{"session_id":"s1"},"view":`, viewOf(1, owner), `}}`));
            else if (method == "session.view")
                reply.payload = parseJSON(viewOf(1, owner));
            if (answer !is null)
                answer(method, payload, reply);
        };
        host = new WorkspaceHost;
        host.paneOptions = (in PaneSpec spec, bool shell) => TerminalViewOptions.init;
        h = SignalledHost(new WakeSignal);
        attach();
    }

    ~this() @system
    {
        if (host !is null)
        {
            if (host.rex !is null)
                host.rex.stop();
            cast(void) host.pool.closeAll();
        }
        if (server !is null)
            server.stop();
    }

    void attach() @system
    {
        host.attachRex(new RexController(RexEndpoint.parse(server.endpoint).value, "host", null, "dev",
            null, 2000, 2000, true, 20, false));
        assert(until(() => host.rexPane.length == 2 && ["block:1", "block:2"]
            .filter!(b => server.requestRecords.canFind!(r => r.startsWith(terminalMethod ~ "process ") && r.canFind(b)))
            .array.length == 2), text(server.requestRecords));
        foreach (block; ["block:1", "block:2"])
        {
            auto hooks = &pane(block).opts.hooks;
            auto write = hooks.clipboardWrite;
            hooks.clipboardWrite = (scope const(char)[] copied) { copies ~= copied.idup; write(copied); };
            hooks.notify = (in Notification n, NotificationRoute route) {
                alerts ~= text(n.title, "|", n.body, n.isSilent ? "|silent" : "");
            };
        }
        settle();
    }

    TerminalView* pane(string block) @system => host.pool.byId(host.rexPane[block]);

    bool until(scope bool delegate() @system holds) @system
    {
        for (const deadline = MonoTime.currTime + 5.seconds; MonoTime.currTime < deadline; Thread.sleep(2.msecs))
        {
            host.pollRex(h);
            if (holds())
                return true;
        }
        return false;
    }

    /// Lets everything that was sent arrive: the title that is sent last does.
    void settle() @system
    {
        const last = text("mark ", ++seq);
        send("block:2", "title_changed", text(`{"title":"`, last, `"}`));
        assert(until(() => host.ws.spec(host.rexPane["block:2"]).titlePin == last));
    }

    void send(string block, string name, string payload) @system
        => server.sendControl(mockEvent(++seq, "block_event", text(`{"block_id":"`, block,
            `","creator_name":"com.superlogical.terminal","name":"`, name, `","payload":`, payload, `}`), "s1"));

    void status(string block, string id, string fields) @system
        => send(block, "program_status_changed", text(`{"id":"`, id, `","reason":"report","record":{"updated_at":"`,
            ++seq, `",`, fields, `}}`));

    /// The rate limit is the workspace's own, and not what these tests are about.
    string[] newAlerts() @system
    {
        settle();
        auto had = alerts;
        alerts = null;
        host.forgetAlertLimit();
        return had;
    }
}

private string viewOf(ulong revision, string owner) @safe
{
    string blockOf(string id, string by) => text(`{"block_id":"`, id, `","label":"shell","creator_name":`,
        `"com.superlogical.terminal","ui":["terminal"],"owner":`, by.length ? `"` ~ by ~ `"` : "null", "}");
    return text(`{"revision":`, revision, `,"session_id":"s1","active_window_id":"w1","windows":[{"window_id":"w1",`,
        `"focused_block_id":"block:1","layers":[{"layer_id":"l1","kind":"tiled","bounds":[0,0,1,1],"layout":{"split":`,
        `{"direction":"horizontal","before":{"block_id":"block:1"},"after":{"block_id":"block:2"}}},"blocks":[`,
        blockOf("block:1", "client:1"), ",", blockOf("block:2", owner), `]}]}]}`);
}

@("rex_report.activity.statesSettingsAndReconnection")
@system unittest
{
    // What the server holds, for each connection.
    string held = `{"records":[{"state":"done","updated_at":"1"},{"id":"a/b","state":"working","progress":40,"updated_at":"2"}]}`;
    auto it = Shown((string method, JSONValue payload, ref MockReply reply) {
        if (payload.type != parseJSON("{}").type || "block_id" !in payload || payload["block_id"].str != "block:1")
            return;
        if (method == terminalMethod ~ "program_status")
            reply.payload = parseJSON(held);
        else if (method == terminalMethod ~ "process")
            reply.payload = parseJSON(`{"last_exit":null,"foreground":{"pid":4,"user_id":0,"name":"python3","script":"/srv/build.py"}}`);
    });
    const one = it.host.rexPane["block:1"], two = it.host.rexPane["block:2"];
    assert(it.until(() => it.host.activities.rows.length == 2));
    assert(it.pane("block:1").foregroundProcessName == "build.py");
    assert(it.newAlerts.length == 0, "it was so before");
    assert(it.host.treeTabs()[0].panes[0].title.startsWith("◐ 40%"), it.host.treeTabs()[0].panes[0].title);

    it.status("block:1", "", `"state":"blocked","kind":"permission","msg":"rm -rf \u202e secret"`);
    auto alerts = it.newAlerts;
    assert(alerts == [text("Pane ", one, " · blocked|Open Activity for details|silent")], text(alerts));
    assert(it.host.activities.rows[0].label.canFind("rm -rf"));
    // Two panes: each has its own.
    it.status("block:2", "", `"state":"error"`);
    assert(it.newAlerts == [text("Pane ", two, " · error|Open Activity for details|silent")]);
    it.status("block:1", "", `"state":"blocked","kind":"permission","msg":"again"`);
    it.status("block:1", "x", `"state":"working"`);
    it.status("block:1", "y", `"state":"sleeping"`);
    assert(it.newAlerts.length == 0, "no new state that interrupts");

    // The settings apply at once.
    it.host.rexActivity.working = it.host.rexActivity.sounds = true;
    it.host.rexActivity.done = false;
    it.status("block:1", "x", `"state":"done"`);
    assert(it.newAlerts.length == 0);
    it.status("block:1", "x", `"state":"working"`);
    assert(it.newAlerts == [text("Pane ", one, " · working|Open Activity for details")]);
    it.host.rexShowsActivity = false;
    assert(it.host.treeTabs()[0].panes[0].title == "shell", it.host.treeTabs()[0].panes[0].title);
    it.host.rexShowsActivity = true;

    // Removed by name: the record below one that goes stays.
    it.send("block:1", "program_status_removed", `{"ids":["","x","y"],"reason":"new reason"}`);
    it.settle();
    assert(it.pane("block:1").programStatuses.records.length == 1
        && it.pane("block:1").programStatuses.find("a/b") !is null);

    // Malformed ones and those that are unknown change nothing.
    it.status("block:1", "bad//id", `"state":"error"`);
    it.send("block:1", "program_status_changed", `{"id":5,"record":[]}`);
    it.send("block:1", "program_status_removed", `{"ids":"all"}`);
    it.send("block:1", "ports_changed", `{"ports":[1]}`);
    it.send("block:1", "process_changed", `{"foreground":"x"}`);
    it.settle();
    assert(it.pane("block:1").programStatuses.records.length == 1);

    // After a reconnection the same records are no news; what changed meanwhile is.
    held = `{"records":[{"id":"a/b","state":"working","progress":40,"updated_at":"2"}]}`;
    it.host.rexActivity.working = false;
    it.server.dropControl();
    size_t reads() => it.server.requestRecords.filter!(r => r.startsWith(terminalMethod ~ "process ")).array.length;
    assert(it.until(() => reads == 4));
    assert(it.newAlerts.length == 0 && it.pane("block:1").programStatuses.records.length == 1);
    held = `{"records":[{"id":"a/b","state":"error","updated_at":"9"}]}`;
    it.server.dropControl();
    assert(it.until(() => reads == 6));
    assert(it.newAlerts == [text("Pane ", one, " · error|Open Activity for details")]);

    // Off withdraws them, and on brings them back.
    void enable(bool on) @system
    {
        ProgramStatusConfig c;
        c.enabled = on;
        it.host.setProgramStatus(c);
        foreach (id, tv; it.host.pool)
            tv.setProgramStatusEnabled(on);
        it.host.refreshActivities();
    }
    enable(false);
    assert(!it.host.activities.rows.length);
    it.status("block:1", "", `"state":"blocked"`);
    it.settle();
    assert(!it.host.activities.rows.length);
    enable(true);
    assert(it.until(() => it.host.activities.rows.length == 1) && it.newAlerts.length == 0);

    // Going back to the local tabs and coming again is a new beginning.
    it.host.detachRex();
    assert(!it.host.activities.rows.length);
    it.attach();
    assert(it.until(() => it.host.activities.rows.length == 1) && it.newAlerts.length == 0);
}

@("rex_report.activity.eventsDuringTheRead")
@system unittest
{
    // The answer stands for the events up to 52; they come before it and after it.
    string event(ulong seq, string state) => mockEvent(seq, "block_event", text(`{"block_id":"block:1","creator_name":`,
        `"com.superlogical.terminal","name":"program_status_changed","payload":{"id":"","record":{"state":"`, state,
        `","updated_at":"`, seq, `"}}}`), "s1");
    auto it = Shown((string method, JSONValue payload, ref MockReply reply) {
        if (method != terminalMethod ~ "program_status" || payload["block_id"].str != "block:1")
            return;
        reply.before = [event(51, "blocked"), event(52, "working"), event(53, "error")];
        reply.seq = 52;
        reply.payload = parseJSON(`{"records":[{"state":"working","updated_at":"52"}]}`);
        reply.after = [event(54, "done")];
    });
    assert(it.until(() => it.host.activities.rows.length == 1 && it.host.activities.rows[0].state == ProgramState.done));
    // "blocked" is older than what was there when the pane came.
    assert(!it.newAlerts.canFind!(a => a.canFind("blocked")));
}

@("rex_report.notifications.routeLogAndLimits")
@system unittest
{
    auto it = Shown(null, "client:2");
    it.send("block:1", "desktop_notification", `{"title":"make","body":"do\u001b[31mne"}`);
    it.send("block:2", "desktop_notification", `{"title":"","body":"bare"}`);
    it.send("block:1", "desktop_notification", `{"title":"","body":""}`);
    it.send("block:1", "desktop_notification", `{"body":7}`);
    assert(it.newAlerts == ["make|do[31mne", "|bare"]);
    assert(it.host.notifications.total == 2);
    assert(it.host.notifications.unseenFrom(it.host.rexPane["block:2"]) == 1);

    it.host.rexActivity.programMessages = false;
    it.send("block:1", "desktop_notification", `{"title":"make","body":"done"}`);
    assert(it.newAlerts.length == 0 && it.host.notifications.total == 2);
}

@("rex_report.titleAndProcess.surviveAView")
@system unittest
{
    auto it = Shown(null);
    const id = it.host.rexPane["block:1"];
    it.send("block:1", "title_changed", `{"title":"bu\u0007ild"}`);
    it.send("block:1", "pwd_changed", `{"pwd":"file:///srv/a%0Ab"}`);
    it.send("block:1", "process_changed", `{"generation":1,"foreground":{"pid":1,"name":"vi\u0000m"},"ancestors":null}`);
    it.server.sendControl(mockEvent(++it.seq, "session_view_changed", `{"session_id":"s1","revision":1}`, "s1"));
    it.settle();
    assert(it.host.ws.spec(id).titlePin == "build" && it.host.ws.spec(id).cwd.length == 0);
    assert(it.pane("block:1").foregroundProcessName == "vim");
    it.send("block:1", "title_changed", `{"title":""}`);
    it.settle();
    assert(it.host.ws.spec(id).titlePin == "shell");
}

/// Answers the reads of `stored` in parts of `part` bytes.
private void answerRead(string method, JSONValue payload, ref MockReply reply, string stored, size_t part = 256 * 1024) @system
{
    if (method != terminalMethod ~ "clipboard_read" && method != terminalMethod ~ "blob_read")
        return;
    const from = cast(size_t) payload["args"]["offset"].get!long;
    const to = from + part < stored.length ? from + part : stored.length;
    reply.payload = JSONValue(["id": payload["args"]["id"], "data": JSONValue(stored[from .. to]),
        "total": JSONValue(stored.length), "eof": JSONValue(to == stored.length)]);
}

@("rex_report.copies.policyOwnershipAndSettings")
@system unittest
{
    auto it = Shown((string method, JSONValue payload, ref MockReply reply) {
        answerRead(method, payload, reply, "abcdefghij", 4);
    }, "client:2");
    string[] copied() { it.settle(); auto c = it.copies; it.copies = null; return c; }

    it.send("block:1", "clipboard_written", `{"text":"here","id":1,"bytes":4}`);
    assert(copied == ["here"]);
    assert(it.host.surfaces.toasts.length == 1 && !it.host.surfaces.toasts[0].text.canFind("here"));
    it.send("block:2", "clipboard_written", `{"text":"theirs","id":2,"bytes":6}`);
    it.send("block:2", "selection_copied", `{"text":"theirs","bytes":6}`);
    it.send("block:1", "selection_copied", `{"text":"not asked for","bytes":13}`);
    assert(copied.length == 0);
    it.host.rexCopiesSelection = true;
    it.send("block:1", "selection_copied", `{"text":"selected","bytes":8}`);
    assert(copied == ["selected"]);

    // From where it is stored, by the method that goes with the event.
    it.send("block:1", "clipboard_written", `{"id":3,"bytes":10}`);
    assert(it.until(() => it.copies.length == 1) && copied == ["abcdefghij"]);
    it.send("block:1", "selection_copied", `{"id":4,"bytes":10}`);
    assert(it.until(() => it.copies.length == 1) && copied == ["abcdefghij"]);
    auto reads = it.server.requestRecords.filter!(r => r.canFind("_read ")).array;
    assert(reads.length == 6 && reads[0].startsWith(terminalMethod ~ "clipboard_read")
        && reads[3].startsWith(terminalMethod ~ "blob_read"));
    assert(reads.map!(r => parseJSON(r[r.canFind("blob") ? terminalMethod.length + 10 : terminalMethod.length + 15 .. $])
        ["args"]["offset"].get!long).array == [0, 4, 8, 0, 4, 8]);

    // No text, and texts that cannot be had.
    it.send("block:1", "clipboard_written", `{}`);
    it.send("block:1", "clipboard_written", `{"text":"abc","bytes":9}`);
    it.send("block:1", "clipboard_written", `{"text":["a"]}`);
    it.send("block:1", "clipboard_written", text(`{"id":5,"bytes":`, rexMaxCopy + 1, `}`));
    it.send("block:1", "selection_copied", `{"bytes":10}`);
    assert(copied.length == 0);
    assert(it.server.requestRecords.filter!(r => r.canFind("_read ")).array.length == 6, "nothing was asked");
    assert(it.host.surfaces.toasts[$ - 1].text.canFind("the server did not keep it"));

    // The user does not let programs write the clipboard.
    it.pane("block:1").opts.policy.osc52Write = false;
    it.send("block:1", "clipboard_written", `{"text":"here","id":1,"bytes":4}`);
    it.send("block:1", "clipboard_written", `{"id":3,"bytes":10}`);
    assert(copied.length == 0 && it.server.requestRecords.filter!(r => r.canFind("_read ")).array.length == 6);
}

@("rex_report.copies.wholeUpToTheCap")
@system unittest
{
    const large = "0123456789abcdef".replicate(rexMaxCopy / 16);
    auto it = Shown((string method, JSONValue payload, ref MockReply reply) {
        answerRead(method, payload, reply, large);
    });
    it.send("block:1", "clipboard_written", text(`{"id":9,"bytes":`, large.length, "}"));
    // What is typed and reported meanwhile does not wait for it.
    it.settle();
    assert(it.until(() => it.copies.length == 1), text(it.host.surfaces.toasts));
    assert(it.copies[0] == large);
}

@("rex_report.copies.refusedCancelledAndOutdated")
@system unittest
{
    import core.atomic : atomicLoad, atomicStore;

    shared int mode;
    enum : int { good, otherId, otherTotal, early, endless, over, refused, held }
    auto it = Shown((string method, JSONValue payload, ref MockReply reply) {
        if (!method.startsWith(terminalMethod) || !method.canFind("_read"))
            return;
        answerRead(method, payload, reply, "abcdefghij", 4);
        final switch (atomicLoad(mode))
        {
            case good: break;
            case otherId: reply.payload["id"] = 1234; break;
            case otherTotal: if (payload["args"]["offset"].get!long) reply.payload["total"] = 11; break;
            case early: reply.payload["eof"] = true; break;
            case endless: reply.payload["data"] = ""; break;
            case over: reply.payload["data"] = "abcdefghijk"; break;
            case refused: reply.errorCode = "not_found"; break;
            case held: reply.isWithheld = payload["args"]["id"].get!long == 3; break;
        }
    });
    foreach (i, want; ["another copy", "changed", "ended early", "no progress", "longer", "the script says so"])
    {
        atomicStore(mode, cast(int) i + 1);
        const before = it.host.surfaces.toasts.length;
        it.send("block:1", "clipboard_written", `{"id":3,"bytes":10}`);
        assert(it.until(() => it.host.surfaces.toasts.length > before), want);
        assert(it.host.surfaces.toasts[$ - 1].text.canFind(want), it.host.surfaces.toasts[$ - 1].text);
        assert(!it.host.surfaces.toasts[$ - 1].text.canFind("abc"));
    }
    assert(it.copies.length == 0, "no part of one");

    size_t asked() => it.server.requestRecords.filter!(r => r.canFind("clipboard_read ")).array.length;
    void hold() @system
    {
        const before = asked;
        it.send("block:1", "clipboard_written", `{"id":3,"bytes":10}`);
        assert(it.until(() => asked > before));
    }

    // A newer one, in another pane, stored or not, makes it worthless.
    atomicStore(mode, cast(int) held);
    hold();
    it.send("block:2", "clipboard_written", `{"text":"newer","id":1,"bytes":5}`);
    assert(it.until(() => it.copies == ["newer"]));
    hold();
    it.send("block:1", "clipboard_written", `{"id":4,"bytes":10}`);
    assert(it.until(() => it.copies == ["newer", "abcdefghij"]), text(it.copies));
    // So does what the user copies here.
    hold();
    it.host.setClipboard("the user's");

    // The connection and the session: what was not there then does not come later.
    atomicStore(mode, cast(int) held);
    hold();
    it.server.dropControl();
    atomicStore(mode, cast(int) good);
    assert(it.until(() => it.server.requestRecords.filter!(r => r.startsWith("session.bootstrap")).array.length == 2));
    it.settle();
    it.settle();
    assert(it.copies.length == 2, text(it.copies));
    atomicStore(mode, cast(int) held);
    hold();
    it.host.detachRex();
    Thread.sleep(50.msecs);
    it.host.pollRex(it.h);
    assert(it.copies.length == 2);
}
