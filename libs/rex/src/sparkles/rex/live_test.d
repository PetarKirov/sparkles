/**
The client against a real Rex server (`TRX3`, `TRX4`, `TRX6`, `TRX8`–`TRX10`).

Each test is skipped without `SPARKLES_REX_SERVER`; docs/specs/terminal/testing.md
says how to get the server. The mock server's tests cover timing and failures that a
real one does not show on request.
*/
module sparkles.rex.live_test;

version (linux)  :
version (unittest)  :

import core.thread : Thread;
import core.time : Duration, MonoTime, msecs, seconds;
import std.algorithm.iteration : filter, map;
import std.algorithm.searching : canFind, count, startsWith;
import std.array : array;
import std.conv : text, to;
import std.json : JSONValue;
import std.typecons : Nullable;

import sparkles.rex;
import sparkles.rex.json : decodeWire;
import sparkles.rex.live_server;
import sparkles.rex.socket : within;
import sparkles.test_runner.attributes : serial, slow;
import sparkles.test_runner.skip : skipTest;

private LiveRexServer startServer() @system
{
    if (!LiveRexServer.isAvailable)
        skipTest(LiveRexServer.skipReason);
    return LiveRexServer.start;
}

/// Runs `work` with a connection to `endpoint`.
private void connected(string endpoint, scope void delegate(ref RexClient, RexControl) work) @system
{
    const to = RexEndpoint.parse(endpoint).value;
    RexLoop.common.run((ref client) {
        auto made = RexControl.connect(client, to, "live test");
        assert(made.hasValue, made.error.toString);
        scope (exit)
            made.value.close();
        work(client, made.value);
    });
}

private RexReply sure(RexResult!RexReply reply) @system
{
    assert(reply.hasValue, reply.error.toString);
    return reply.value;
}

private RexReply bootstrap(RexControl control, string session) @system
    => sure(control.request("session.bootstrap",
        RexBootstrapRequest("all", session, Nullable!(string[])([session]))));

/// One terminal's stream: the snapshot, and what came after it.
private struct Terminal
{
    RexDataStream stream;
    SnapshotBuffer framer;
    RexApcParser apcs;
    size_t snapshotBytes;
    string output;
    RexApcMetadata[] messages;

    static Terminal open(ref RexClient client, RexControl control, in LiveSession session) @system
    {
        RexDataConnectRequest wanted = {sessionId: session.id, blockId: session.block,
            subprotocol: rexTerminalSubprotocol};
        auto reply = decodeWire!RexDataConnectReply(sure(control.request("data.connect", wanted)).payload);
        assert(reply.hasValue, reply.error.toString);
        auto made = RexDataStream.connect(client, control.endpoint, reply.value.ticket);
        assert(made.hasValue, made.error.toString);
        auto terminal = Terminal(made.value, new SnapshotBuffer, new RexApcParser(made.value.nonce));
        assert(terminal.readUntil(client, t => t.snapshotBytes != 0), "no snapshot came");
        return terminal;
    }

    /// Reads one chunk; the error when there is none.
    RexError read() @system
    {
        auto chunk = stream.readChunk();
        if (chunk.hasError)
            return chunk.error;
        const(ubyte)[] live = chunk.value;
        if (snapshotBytes == 0)
        {
            auto pushed = framer.push(live);
            assert(pushed.hasValue, pushed.error.toString);
            if (!pushed.value.finished)
                return RexError.init;
            snapshotBytes = pushed.value.snapshot.length;
            live = pushed.value.tail;
        }
        auto fed = apcs.feed(live, (RexApcPart part) {
            if (part.kind == RexApcPartKind.output)
                output ~= cast(const(char)[]) part.output;
            else
                messages ~= part.metadata;
        });
        assert(!fed.hasError, fed.error.toString);
        return RexError.init;
    }

    /// Reads until `holds`, for at most `atMost`.
    bool readUntil(ref RexClient client, scope bool delegate(ref Terminal) @system holds,
        Duration atMost = 10.seconds) @system
    {
        bool isSo;
        cast(void) within(client, atMost, {
            do
                isSo = holds(this);
            while (!isSo && read() == RexError.init);
        });
        return isSo;
    }

    bool shows(ref RexClient client, string what, Duration atMost = 10.seconds) @system
        => readUntil(client, t => t.output.canFind(what), atMost);

    /// Continues after the connection broke, as the application does.
    RexError resume(ref RexClient client, const ref RexEndpoint endpoint) @system
    {
        const left = stream.disconnect();
        auto again = RexDataStream.resume(client, endpoint, left.token, left.offset, left.nonce);
        if (again.hasError)
            return again.error;
        stream = again.value;
        return RexError.init;
    }
}

private struct KeyEvent
{
    static struct Payload { string text; string key = "unidentified"; string action = "press"; }
    string type = "key";
    Payload payload;
}

private struct PasteEvent
{
    static struct Payload { string text; }
    string type = "paste";
    Payload payload;
}

private struct InputRequest(Event)
{
    string session_id, block_id;
    Event event;
}

private void type(RexControl control, in LiveSession to, string keys) @system
{
    foreach (dchar key; keys)
    {
        auto sent = control.post("block.event", InputRequest!KeyEvent(to.id, to.block,
            KeyEvent(payload: KeyEvent.Payload(key.to!string))));
        assert(!sent.hasError, sent.error.toString);
    }
}

private void paste(RexControl control, in LiveSession to, string what) @system
{
    auto sent = control.post("block.event", InputRequest!PasteEvent(to.id, to.block,
        PasteEvent(payload: PasteEvent.Payload(what))));
    assert(!sent.hasError, sent.error.toString);
}

private bool eventually(scope bool delegate() @system holds, Duration atMost = 10.seconds) @system
{
    const deadline = MonoTime.currTime + atMost;
    while (!holds())
    {
        if (MonoTime.currTime > deadline)
            return false;
        Thread.sleep(20.msecs);
    }
    return true;
}

// TRX3, TRX10: the Unix socket, TCP and TLS carry the same session.
@("rex.live.everyTransportShowsTheSameTerminal")
@serial @system unittest
{
    import std.file : write;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.tls.config : TlsServerConfig;
    import sparkles.tls.testing : TestAuthority;

    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("everywhere");
    auto authority = new TestAuthority, stranger = new TestAuthority("Somebody else");
    auto plain = new RexRelay(server.socketPath);
    scope (exit) plain.stop();
    auto secure = new RexRelay(server.socketPath,
        TlsServerConfig.create([authority.issue("DNS:localhost").credentials]).value);
    scope (exit) secure.stop();
    auto untrusted = new RexRelay(server.socketPath,
        TlsServerConfig.create([stranger.issue("DNS:localhost,IP:127.0.0.1").credentials]).value);
    scope (exit) untrusted.stop();

    // The system's trust is read when a loop connects first, so it gets a fresh one.
    const authorities = buildPath(server.home, "authorities.pem");
    write(authorities, authority.pem);
    const before = environment.get("SSL_CERT_FILE");
    cast(void) RexLoop.finish(1.seconds);
    environment["SSL_CERT_FILE"] = authorities;
    scope (exit)
    {
        cast(void) RexLoop.finish(1.seconds);
        if (before is null)
            environment.remove("SSL_CERT_FILE");
        else
            environment["SSL_CERT_FILE"] = before;
    }

    foreach (i, endpoint; [server.endpoint, text("ws://127.0.0.1:", plain.port), text("wss://localhost:", secure.port)])
        connected(endpoint, (ref client, control) {
            assert(control.welcome.apiRevision == rexApiRevision);
            cast(void) bootstrap(control, session.id);
            auto terminal = Terminal.open(client, control, session);
            scope (exit) terminal.stream.close();
            control.type(session, text("echo via-$((", i, "+40))\r"));
            assert(terminal.shows(client, text("via-", i + 40)), endpoint);
        });

    RexError refusal(string endpoint)
    {
        RexError why;
        const to = RexEndpoint.parse(endpoint).value;
        RexLoop.common.run((ref client) {
            auto made = RexControl.connect(client, to);
            assert(made.hasError, endpoint ~ " was accepted");
            why = made.error;
        });
        return why;
    }

    const wrongName = refusal(text("wss://127.0.0.1:", secure.port));
    const wrongAuthority = refusal(text("wss://localhost:", untrusted.port));
    assert(wrongName.kind == RexErrorKind.transport, wrongName.toString);
    assert(wrongAuthority.kind == RexErrorKind.transport, wrongAuthority.toString);
    assert(wrongName.message != wrongAuthority.message, wrongName.message);
    assert(secure.opened(RexRelayKind.control) == 1 && untrusted.opened(RexRelayKind.control) == 0,
        "a request reached a server that was not verified");
}

// TRX12: browsing attaches to nothing and owns nothing.
@("rex.live.catalogLeavesNoTrace")
@serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto first = server.makeSession("first"), second = server.makeSession("second");
    connected(server.endpoint, (ref client, control) {
        auto boot = parseBootstrap(sure(control.request("session.bootstrap",
            RexBootstrapRequest("session", null, Nullable!(string[])([])))).payload);
        assert(boot.hasValue, boot.error.toString);
        assert(!boot.value.hasSelected && boot.value.attached.length == 0);
        assert(boot.value.sessions.map!(s => s.label).array == ["first", "second"]);
        foreach (session; [first, second])
        {
            auto view = control.sessionView(session.id);
            assert(view.hasValue, view.error.toString);
            assert(view.value.value.blocks.length == 1 && view.value.value.blocks[0].isTerminal);
            // The command that asks is attached itself.
            auto clients = server.call("session.list_clients", JSONValue(["session_id": session.id]));
            assert(!clients.toString.canFind(control.welcome.clientId), clients.toString);
            assert("owner" !in server.viewOf(session.id)["windows"][0]["layers"][0]["blocks"][0]);
        }
    });
}

// TRX9: a thousand keys in order while nobody waits for an answer, then a paste that
// is far larger than what a terminal's line can hold.
@("rex.live.typingAndPastingKeepTheirOrder")
@serial @system unittest
{
    import std.digest.sha : sha256Of, toHexString, LetterCase;
    import std.path : buildPath;
    import std.file : exists, getSize, read;
    import std.range : iota;

    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("typing");
    auto relay = new RexRelay(server.socketPath);
    scope (exit) relay.stop();
    const typed = buildPath(server.home, "typed"), pasted = buildPath(server.home, "pasted");
    const keys = 200.iota.map!(i => text(i, '.')).array.to!(string[]);
    string line;
    foreach (key; keys)
        line ~= key;
    string big;
    foreach (i; 0 .. 20_000)
        big ~= text("line ", i, " of a paste\n");

    string[] refused;
    connected(text("ws://127.0.0.1:", relay.port), (ref client, control) {
        control.onRefused = (string method, RexError e) { refused ~= method ~ ": " ~ e.toString; };
        cast(void) bootstrap(control, session.id);
        control.type(session, "cat > " ~ typed ~ "\r");
        control.type(session, line ~ "\r\x04");
        control.type(session, "cat > " ~ pasted ~ "\r");
        // The relay stops reading while the paste is under way: nothing may be lost.
        relay.stall(RexRelayKind.control, true);
        size_t from;
        while (from < big.length)
        {
            const until = from + 200_000 < big.length ? from + 200_000 : big.length;
            control.paste(session, big[from .. until]);
            from = until;
            if (from > 200_000)
                relay.stall(RexRelayKind.control, false);
        }
        control.type(session, "\x04");
        // The server drops the input that it has not carried out when its client leaves.
        // This method waits for its turn behind it.
        static struct Focus { string session_id, block_id; }
        cast(void) sure(control.request("session.focus_block", Focus(session.id, session.block)));
    });
    assert(refused.length == 0, text("refused: ", refused));
    assert(eventually(() => typed.exists && typed.getSize == line.length + 1), "the typed line is incomplete");
    assert(read(typed) == line ~ "\n", "the keys changed places");
    assert(eventually(() => pasted.exists && pasted.getSize >= big.length, 20.seconds),
        text("the paste is incomplete: ", pasted.exists ? pasted.getSize : 0, " of ", big.length));
    assert(sha256Of(read(pasted)) == sha256Of(big), "the paste changed on its way");
}

// TRX9: a terminal has one owner, and its size is the owner's.
@("rex.live.twoClientsContendForATerminal")
@serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("contended");

    static struct Ownership { string session_id; string[] block_ids; string mode; }
    static struct Release { string session_id; string[] block_ids; }
    static struct Size { ushort columns, rows; }
    static struct Resize { string session_id, block_id; Size args; }

    string owner() @system
    {
        auto block = server.viewOf(session.id)["windows"][0]["layers"][0]["blocks"][0];
        auto found = "owner" in block;
        return found ? found.str : null;
    }

    connected(server.endpoint, (ref client, one) {
        cast(void) bootstrap(one, session.id);
        auto made = RexControl.connect(client, one.endpoint, "other");
        assert(made.hasValue, made.error.toString);
        auto two = made.value;
        scope (exit) two.close();
        cast(void) bootstrap(two, session.id);
        assert(one.welcome.clientId != two.welcome.clientId);

        cast(void) sure(one.request("session.own_block", Ownership(session.id, [session.block], "take")));
        assert(owner == one.welcome.clientId);
        cast(void) sure(one.request("com.superlogical.terminal.resize",
            Resize(session.id, session.block, Size(101, 31))));
        // Asking gets nothing while there is an owner; taking does.
        cast(void) sure(two.request("session.own_block", Ownership(session.id, [session.block], "request")));
        assert(owner == one.welcome.clientId, "a request took the terminal");
        cast(void) sure(two.request("session.own_block", Ownership(session.id, [session.block], "take")));
        assert(owner == two.welcome.clientId);
        cast(void) sure(two.request("com.superlogical.terminal.resize",
            Resize(session.id, session.block, Size(77, 21))));
        auto terminal = Terminal.open(client, two, session);
        scope (exit) terminal.stream.close();
        two.type(session, "echo size=$(stty size)\r");
        assert(terminal.shows(client, "size=21 77"), terminal.output);
        assert(terminal.messages.filter!(m => m.kind == RexApcKind.resize).array[$ - 1].resize.cols == 77);
        cast(void) sure(two.request("session.disown_block", Release(session.id, [session.block])));
        assert(owner != two.welcome.clientId);
        // The loser learns of each change.
        size_t changes;
        cast(void) within(client, 5.seconds, {
            while (changes < 2)
                changes += one.nextEvents.value.count!(e => e.name == "block_owner_changed");
        });
        assert(changes >= 2, "the first owner was not told");
    });
}

// TRX6: the stream continues at the exact byte, any number of times.
@("rex.live.resumedOutputHasNoGapAndNoRepeat")
@serial @system unittest
{
    import std.string : lineSplitter;

    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("counting");
    auto relay = new RexRelay(server.socketPath);
    scope (exit) relay.stop();
    enum lines = 30_000;

    connected(text("ws://127.0.0.1:", relay.port), (ref client, control) {
        cast(void) bootstrap(control, session.id);
        auto terminal = Terminal.open(client, control, session);
        scope (exit) terminal.stream.close();
        control.type(session, text("i=0; while [ $i -lt ", lines, " ]; do echo N$i; i=$((i+1)); done; echo E''ND\r"));
        uint drops;
        foreach (mark; [1000, 7000, 15_000, 28_000])
        {
            assert(terminal.shows(client, text("N", mark, "\r\n")), text("no line ", mark));
            drops += relay.drop(RexRelayKind.data);
            while (terminal.read() == RexError.init) {} // what was already here
            const why = terminal.resume(client, control.endpoint);
            assert(why == RexError.init, why.toString);
        }
        assert(drops == 4);
        assert(terminal.shows(client, "END\r\n"), "the output did not end");
        uint next;
        foreach (line; terminal.output.lineSplitter.filter!(l => l.startsWith("N") && l.length > 1))
            assert(line == text("N", next++), text("line ", next - 1, " is ", line));
        assert(next == lines);
        // Nothing of it needed the control connection, which stays.
        assert(relay.opened(RexRelayKind.control) == 1 && !control.hasEnded);
    });
}

// TRX6: a resume at a wrong offset is refused, and a fresh ticket starts over.
@("rex.live.refusedResumeStartsOver")
@serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("refused");
    connected(server.endpoint, (ref client, control) {
        cast(void) bootstrap(control, session.id);
        auto terminal = Terminal.open(client, control, session);
        control.type(session, "echo before-$((20+3))\r");
        assert(terminal.shows(client, "before-23"));
        const left = terminal.stream.disconnect();
        auto wrong = RexDataStream.resume(client, control.endpoint, left.token, left.offset + 1000, left.nonce);
        assert(wrong.hasError && wrong.error.kind == RexErrorKind.rejected, "a wrong offset was accepted");
        auto again = Terminal.open(client, control, session);
        scope (exit) again.stream.close();
        assert(again.stream.nonce != left.nonce);
        control.type(session, "echo after-$((20+4))\r");
        assert(again.shows(client, "after-24"));
        assert(!again.output.canFind("before-23"), "old output was replayed as new");
    });
}

// TRX4: the client keeps its identity, its sequence starts again, and input that the
// old connection took is not sent a second time.
@("rex.live.reconnectedClientStartsANewSequence")
@serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("again");
    auto relay = new RexRelay(server.socketPath);
    scope (exit) relay.stop();
    const to = RexEndpoint.parse(text("ws://127.0.0.1:", relay.port)).value;
    RexLoop.common.run((ref client) {
        auto first = RexControl.connect(client, to, "live test").value;
        const was = bootstrap(first, session.id);
        foreach (i; 0 .. 20)
            cast(void) sure(first.request("session.set_label",
                JSONValue(["session_id": session.id, "label": text("label ", i)])));
        const late = sure(first.request("session.view", RexSessionViewRequest(session.id)));
        assert(late.seq >= was.seq + 20, text(late.seq));
        const token = first.reconnectToken, id = first.welcome.clientId;
        assert(relay.drop(RexRelayKind.control) == 1);
        assert(eventually(() { auto e = first.nextEvents; return e.hasError; }));
        first.close();

        auto second = RexControl.connect(client, to, "live test", "dev", token);
        assert(second.hasValue, second.error.toString);
        scope (exit) second.value.close();
        assert(second.value.welcome.resumed && second.value.welcome.clientId == id);
        assert(second.value.reconnectToken.length && second.value.reconnectToken != token);
        const now = bootstrap(second.value, session.id);
        assert(now.seq < late.seq, "the sequence went on over connections");
        assert(parseBootstrap(now.payload).value.attached[0].session.label == "label 19");

        // The old token is worth nothing.
        auto third = RexControl.connect(client, to, "live test", "dev", token);
        assert(third.hasValue, third.error.toString);
        scope (exit) third.value.close();
        assert(!third.value.welcome.resumed && third.value.welcome.clientId != id);
    });
}

// TRX4: what a response includes, by its sequence.
@("rex.live.responsesCoverTheEventsBeforeThem")
@serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("covered");
    connected(server.endpoint, (ref client, control) {
        cast(void) bootstrap(control, session.id);
        foreach (i; 0 .. 10)
            server.call("session.set_label", JSONValue(["session_id": session.id, "label": text("label ", i)]));
        const reply = sure(control.request("session.view", RexSessionViewRequest(session.id)));
        const view = parseView(reply.payload).value;
        assert(view.label == "label 9");
        auto events = control.takeEvents;
        foreach (i, e; events[0 .. $ - 1])
            assert(events[i + 1].seq == e.seq + 1, "the sequence has a gap");
        foreach (e; events.filter!(e => e.seq <= reply.seq && e.name == "session_view_changed"))
        {
            assert(e.sessionId == session.id);
            assert(decodeWire!RexSessionViewChangedPayload(e.payload).value.revision <= view.revision);
        }
        assert(events.count!(e => e.seq <= reply.seq && e.name == "session_label_changed") == 10);
    });
}

// TRX9: what programs report arrives as the block events that the client reads.
@("rex.live.programsReportThroughBlockEvents")
@serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("reports");
    connected(server.endpoint, (ref client, control) {
        cast(void) bootstrap(control, session.id);
        RexBlockEventPayload[] events;
        void await(string name) @system
        {
            cast(void) within(client, 10.seconds, {
                while (!events.canFind!(e => e.name == name))
                {
                    auto batch = control.nextEvents;
                    if (batch.hasError)
                        return;
                    foreach (e; batch.value.filter!(e => e.name == "block_event"))
                        events ~= decodeWire!RexBlockEventPayload(e.payload).value;
                }
            });
            assert(events.canFind!(e => e.name == name), text("no ", name, " among ", events.map!(e => e.name)));
        }

        control.type(session, `printf '\033]2;a title\007\033]7;file:///tmp\007\007'` ~ "\r");
        control.type(session, `printf '\033]777;notify;Build;it is done\007\033]52;c;aGVsbG8=\007'` ~ "\r");
        control.type(session, `printf '\033]7501;state=working:title=Q29tcGlsZQ==:progress=40\033\\'; sleep 1` ~ "\r");
        foreach (name; ["title_changed", "pwd_changed", "bell", "desktop_notification", "clipboard_written",
                "program_status_changed", "process_changed"])
            await(name);
        foreach (e; events)
        {
            assert(e.blockId == session.block && e.creatorName == "com.superlogical.terminal");
            if (e.name == "title_changed")
                assert(decodeWire!RexTitleChangedPayload(e.payload).value.title == "a title");
            else if (e.name == "pwd_changed")
                assert(decodeWire!RexPwdChangedPayload(e.payload).value.pwd.canFind("/tmp"), e.payload.toString);
        }
    });
}

// TRX6: the server forgets a stream after its retention time, and a ticket helps then.
@("rex.live.expiredStreamStartsOver")
@slow @serial @system unittest
{
    auto server = startServer();
    scope (exit) server.stop();
    auto session = server.makeSession("expired");
    connected(server.endpoint, (ref client, control) {
        cast(void) bootstrap(control, session.id);
        auto terminal = Terminal.open(client, control, session);
        const retention = terminal.stream.retentionMs;
        assert(retention > 0 && retention <= 120_000, text(retention));
        const left = terminal.stream.disconnect();
        const until = MonoTime.currTime + retention.msecs + 3.seconds;
        while (MonoTime.currTime < until)
            assert(!control.nextEvents(until).hasError, "the control connection ended");
        auto late = RexDataStream.resume(client, control.endpoint, left.token, left.offset, left.nonce);
        assert(late.hasError && late.error.kind == RexErrorKind.rejected, "the stream did not expire");
        auto again = Terminal.open(client, control, session);
        scope (exit) again.stream.close();
        control.type(session, "echo alive-$((20+5))\r");
        assert(again.shows(client, "alive-25"));
    });
}
