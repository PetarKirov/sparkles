/**
The Rex control connection: HELLO/WELCOME, correlated requests, events and
their sequence ordering.

$(LREF RexControlCore) is the pure state machine; $(LREF RexControl) adds the
connection. A response carries the `seq` of the last event queued before the
request started: the caller applies the response first, then skips queued
events with `seq <= response.seq`, and applies later events. The core queues
every event it receives so the caller can do that in order.
*/
module sparkles.rex.control;

import core.time : MonoTime, msecs;
import std.conv : text, to;
import std.json : JSONType, JSONValue;
import std.string : replace;
import std.typecons : Nullable;

import sparkles.base.expected : err;
import sparkles.base.sync : AutoResetEvent, ManualResetEvent, WaitStatus;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.scope_ : checkCancellation, Scope;
import sparkles.test_runner.attributes : serial;
import sparkles.websocket.client : WsType;
import sparkles.wired : WireInvalid, WireName, WireOptional, WireSkip;
import sparkles.wired.json : JsonKind, JsonValue, parseJsonDocument;

import sparkles.rex.endpoint : decodePercents, RexEndpoint, RexScheme;
import sparkles.rex.errors : RexError, RexErrorKind, RexResult, rexFail;
import sparkles.rex.json : decodeWire, decodeWireView, encodeWire, invalidJson, mayBeAbsent,
    ownJson, wireField, wireString, wireULong;
import sparkles.rex.loop : inScope, RexClient, RexLoop;
import sparkles.rex.socket : closeSocket, openSocket, rexControlSubprotocol, rexErrorOf, RexSocket, within;
import sparkles.rex.ssh : reachOverSsh, RexSshDesk, RexSshLease;
import sparkles.rex.view;

/// The control API revision this client speaks.
enum uint rexApiRevision = 64;
/// The oldest control API revision this client accepts.
enum uint rexMinApiRevision = 0;
/// The creator of terminal blocks.
enum string rexTerminalCreator = "com.superlogical.terminal";
/// The control endpoint's path.
enum string rexControlPath = "/api/control";
/// The largest hello the server accepts, in bytes.
enum size_t rexMaxHelloBytes = 512;
/// How many requests may be unanswered before another one that nobody waits for.
enum size_t rexMaxPosted = 64;

/// An empty request payload.
struct RexEmptyArgs
{
}

/// The client's description in a HELLO.
struct RexClientInfo
{
    string kind = "app";
    string platform;
    string name = "sparkles:terminal";
    string versionText = "dev";
    string label;
}

/// The server's first control message.
struct RexWelcome
{
    string protocol;
    uint apiRevision;
    uint apiServerRevision;
    uint apiMinRevision;
    size_t maxMessageBytes = 1_048_576;
    string clientId;
    string reconnectToken;
    bool resumed;
    string[] features;
}

/// The options for a HELLO.
struct RexHelloOptions
{
    RexClientInfo client;
    string reconnectToken;
    uint apiRevision = rexApiRevision;
    uint apiMinRevision = rexMinApiRevision;
}

/// A method's reply: the last queued event's `seq`, and the payload or error.
struct RexReply
{
    string id;
    ulong seq;
    JSONValue payload;
    bool ok = true;
    RexError error;
}

/// One server event, with the session event's name and fields flattened.
struct RexEvent
{
    ulong seq;
    string sessionId;
    string name;
    JSONValue payload;

    /// Whether the event belongs to a session.
    bool hasSession() const
        => sessionId.length != 0;
}

/// A decoded response, and the last event that was queued before its request
/// (`RexEventOrder`).
struct RexSequenced(T)
{
    ulong seq; ///
    T value;   ///
}

/// The payload of an `event_dropped` event: the server left out an event that was too
/// large, and what it changed has to be fetched.
struct RexEventDroppedPayload
{
    @WireName("event_type") @mayBeAbsent
    string eventType;
    @WireName("session_id") @mayBeAbsent
    string sessionId;
    @WireName("block_id") @mayBeAbsent
    string blockId;
    @WireName("block_event_name") @mayBeAbsent
    string blockEventName;
}

/// The payload of a `session_view_changed` event.
struct RexSessionViewChangedPayload
{
    @WireName("session_id") @mayBeAbsent
    string sessionId;
    @mayBeAbsent
    ulong revision;
}

/// The payload of a `block_closed` event.
struct RexBlockClosedPayload
{
    @WireName("block_id") @mayBeAbsent
    string blockId;
    @WireName("session_id") @mayBeAbsent
    string sessionId;
}

/// The payload of a `session_destroyed` event.
struct RexSessionDestroyedPayload
{
    @WireName("session_id") @mayBeAbsent
    string sessionId;
}

/// The payload of a `block_event` event: what a block's creator reports.
struct RexBlockEventPayload
{
    @WireName("block_id") @mayBeAbsent
    string blockId;
    @WireName("session_id") @mayBeAbsent
    string sessionId;
    /// The creator that made the block. It gives `name` and `payload` their meaning.
    @WireName("creator_name") @mayBeAbsent
    string creatorName;
    @mayBeAbsent
    string name; ///
    /// The event's fields, in the shape the creator lists for it.
    @mayBeAbsent
    JSONValue payload;

    /// Whether a terminal reports it, which decides what `name` means.
    bool isOfTerminal() const @safe pure nothrow @nogc
        => creatorName.length == 0 || creatorName == rexTerminalCreator;
}

/// The payload of a `title_changed` block event.
struct RexTitleChangedPayload
{
    @mayBeAbsent
    string title;
}

/// The payload of a `session_created` event.
struct RexSessionCreatedPayload
{
    @mayBeAbsent
    RexSessionInfo session;

    private string sessionId() const @safe pure nothrow @nogc => session.sessionId;
}

/// The payload of a `session_moved` or `session_label_changed` event.
struct RexSessionRefPayload
{
    @WireName("session_id") @mayBeAbsent
    string sessionId;
}

/// The payload of a `pwd_changed` block event.
struct RexPwdChangedPayload
{
    /// A `file://` URL when the program set it with OSC 7, or a plain path.
    @mayBeAbsent
    string pwd;

    /// The directory's path on the server's machine; null when `pwd` names none.
    string directory() const @safe
    {
        import std.algorithm.searching : findSplitBefore, startsWith;

        if (!pwd.startsWith("file://"))
            return pwd;
        auto path = decodePercents(pwd["file://".length .. $].findSplitBefore("/")[1]);
        return path.hasValue ? path.value : null;
    }
}

///
@("rex.control.pwdChanged.directory")
@safe
unittest
{
    static string of(string pwd) => RexPwdChangedPayload(pwd).directory;
    assert(of("file://host/home/me/a%20b") == "/home/me/a b");
    assert(of("file:///tmp") == "/tmp");
    assert(of("/srv/100%") == "/srv/100%", "a plain path has no escapes");
    assert(of("file://host") is null && of("file:///bad%2") is null);
}

/// What one received text message was.
struct RexIncoming
{
    enum Kind : ubyte { none, reply, event, welcome }
    Kind kind;
    RexReply reply;
    RexEvent event;
}

// Wired records for the stable control envelopes.
private struct RexClientInfoWire
{
    @mayBeAbsent
    string kind;
    @mayBeAbsent
    string platform;
    @mayBeAbsent
    string name;
    @WireName("version") @mayBeAbsent
    string versionText;
    @mayBeAbsent
    string label;
}

private struct RexHelloWire
{
    string type = "hello";
    @WireName("api_revision")
    uint apiRevision;
    @WireName("api_min_revision")
    uint apiMinRevision;
    RexClientInfoWire client;
    @WireName("reconnect_token") @mayBeAbsent
    string reconnectToken;
}

private struct RexWelcomeLimitsWire
{
    @WireName("max_message_bytes")
    ulong maxMessageBytes;
}

private struct RexWelcomeClientWire
{
    @mayBeAbsent
    string id;
    @WireName("reconnect_token")
    @mayBeAbsent
    string reconnectToken;
    @mayBeAbsent
    bool resumed;
}

private struct RexWelcomeWire
{
    @mayBeAbsent
    string type;
    @mayBeAbsent
    string protocol;
    @WireName("api_revision")
    @mayBeAbsent
    uint apiRevision;
    @WireName("api_server_revision")
    @mayBeAbsent
    uint apiServerRevision;
    @WireName("api_min_revision")
    @mayBeAbsent
    uint apiMinRevision;
    RexWelcomeLimitsWire limits;
    @mayBeAbsent
    RexWelcomeClientWire client;
    @mayBeAbsent
    string[] features;
}

private struct RexErrorWire
{
    @mayBeAbsent
    string message;
    @mayBeAbsent
    string code;
    @mayBeAbsent
    int status;
}

private struct RexResponseWire
{
    @mayBeAbsent
    string type;
    @mayBeAbsent
    string id;
    @mayBeAbsent
    ulong seq;
    @mayBeAbsent
    JSONValue payload;
    @mayBeAbsent
    Nullable!RexErrorWire error;
}

private struct RexEventHeaderWire
{
    @mayBeAbsent
    string type;
    @mayBeAbsent
    ulong seq;
}

private struct RexInnerEventWire
{
    @mayBeAbsent
    string type;
    @mayBeAbsent
    JSONValue payload;
}

private struct RexSessionEventWire
{
    @WireName("session_id")
    @mayBeAbsent
    string sessionId;
    @mayBeAbsent
    RexInnerEventWire event;
}

private struct RexLenientSessionRefWire
{
    @WireName("session_id")
    @WireOptional(WireSkip.whenDefault, WireInvalid.useDefault)
    string sessionId;
}

private bool decodeEventSessionId(Payload)(JsonValue payload, ref string sessionId,
    out RexError error) @system
{
    auto decoded = decodeWireView!Payload(payload);
    if (decoded.hasError)
    {
        error = decoded.error;
        return false;
    }
    sessionId = decoded.value.sessionId;
    return true;
}

private struct RexRequestWire(Payload)
{
    string type = "request";
    string id;
    string method;
    Payload payload;
}

/// The pure control protocol state machine.
class RexControlCore
{
    RexWelcome welcome;
    private ulong nextId = 1;
    private bool accepted;
    /// Events received and not yet taken by the caller.
    RexEvent[] queued;

    /// Builds a HELLO text. It must be under 512 bytes.
    static RexResult!string hello(RexHelloOptions opts) @system
    {
        RexHelloWire wire;
        wire.apiRevision = opts.apiRevision;
        wire.apiMinRevision = opts.apiMinRevision;
        wire.client.kind = opts.client.kind.length ? opts.client.kind : null;
        wire.client.platform = opts.client.platform.length ? opts.client.platform : null;
        wire.client.name = opts.client.name.length ? opts.client.name : null;
        wire.client.versionText = opts.client.versionText.length ? opts.client.versionText : null;
        wire.client.label = opts.client.label.length ? opts.client.label : null;
        wire.reconnectToken = opts.reconnectToken.length ? opts.reconnectToken : null;
        auto encoded = encodeWire(wire);
        if (encoded.hasError)
            return rexFail!string(encoded.error.kind, encoded.error.message);
        if (encoded.value.length >= rexMaxHelloBytes)
            return rexFail!string(RexErrorKind.config,
                "the hello is " ~ encoded.value.length.to!string ~ " bytes; the server accepts less than " ~ rexMaxHelloBytes.to!string);
        return encoded;
    }

    /// Reads the server's first message, which must be a WELCOME.
    static RexResult!RexControlCore accept(scope const(char)[] text) @system
    {
        auto parsed = parseJsonDocument(text);
        if (parsed.hasError)
            return rexFail!RexControlCore(RexErrorKind.protocol, invalidJson(parsed.error, text));
        auto decoded = decodeWireView!RexWelcomeWire(parsed.document.root);
        if (decoded.hasError)
            return rexFail!RexControlCore(decoded.error.kind, decoded.error.message);
        auto w = decoded.value;
        if (w.type != "welcome")
            return rexFail!RexControlCore(RexErrorKind.protocol, "the first message was not a welcome");
        if (w.protocol != rexControlSubprotocol)
            return rexFail!RexControlCore(RexErrorKind.protocol,
                "unexpected control protocol: " ~ w.protocol);
        if (w.apiRevision < rexMinApiRevision || w.apiRevision > rexApiRevision)
            return rexFail!RexControlCore(RexErrorKind.protocol,
                "the server's api_revision " ~ w.apiRevision.to!string
                ~ " is outside the offered range " ~ rexMinApiRevision.to!string
                ~ ".." ~ rexApiRevision.to!string);
        if (w.limits.maxMessageBytes == 0)
            return rexFail!RexControlCore(RexErrorKind.protocol, "the server's max_message_bytes is zero");
        auto core = new RexControlCore;
        core.welcome.protocol = w.protocol;
        core.welcome.apiRevision = w.apiRevision;
        core.welcome.apiServerRevision = w.apiServerRevision;
        core.welcome.apiMinRevision = w.apiMinRevision;
        core.welcome.maxMessageBytes = cast(size_t) w.limits.maxMessageBytes;
        core.welcome.clientId = w.client.id;
        core.welcome.reconnectToken = w.client.reconnectToken;
        core.welcome.resumed = w.client.resumed;
        core.welcome.features = w.features;
        core.accepted = true;
        return RexResult!RexControlCore(core);
    }

    /// Builds a request text and returns its id and text.
    RexResult!string makeRequest(Payload)(string method, Payload payload,
        out string id) @system
    {
        if (!accepted)
            return rexFail!string(RexErrorKind.protocol, "the control connection has no welcome yet");
        id = nextId.to!string;
        nextId++;
        RexRequestWire!Payload root;
        root.id = id;
        root.method = method;
        root.payload = payload;
        auto encoded = encodeWire(root);
        if (encoded.hasError)
            return rexFail!string(encoded.error.kind, encoded.error.message);
        if (encoded.value.length > welcome.maxMessageBytes)
            return rexFail!string(RexErrorKind.tooLarge, "the request exceeds the server's message limit");
        return encoded;
    }

    /// ditto — a generic owned JSON payload.
    RexResult!string makeRequest(string method, JSONValue payload, out string id) @system
    {
        auto args = payload.type == JSONType.null_ ? JSONValue.emptyObject : payload;
        return makeRequest!JSONValue(method, args, id);
    }

    /// Feeds one text message from the server.
    RexResult!RexIncoming receive(scope const(char)[] text) @system
    {
        auto parsed = parseJsonDocument(text);
        if (parsed.hasError)
            return rexFail!RexIncoming(RexErrorKind.protocol, invalidJson(parsed.error, text));
        auto root = parsed.document.root;
        if (root.kind != JsonKind.object)
            return RexResult!RexIncoming(RexIncoming(RexIncoming.Kind.none));
        const type = wireString(root, "type");
        if (type == "response")
        {
            auto decoded = decodeWireView!RexResponseWire(root);
            if (decoded.hasError)
                return rexFail!RexIncoming(decoded.error.kind, decoded.error.message);
            auto w = decoded.value;
            RexIncoming in_;
            in_.kind = RexIncoming.Kind.reply;
            in_.reply.id = w.id;
            in_.reply.seq = w.seq;
            if (!w.error.isNull)
            {
                auto e = w.error.get;
                in_.reply.ok = false;
                in_.reply.error = RexError(RexErrorKind.api, e.message, e.code, e.status);
            }
            else
                in_.reply.payload = w.payload.type == JSONType.null_ ? JSONValue.emptyObject : w.payload;
            return RexResult!RexIncoming(in_);
        }
        if (type == "event")
        {
            auto header = decodeWireView!RexEventHeaderWire(root);
            if (header.hasError)
                return rexFail!RexIncoming(header.error.kind, header.error.message);
            RexIncoming in_;
            in_.kind = RexIncoming.Kind.event;
            in_.event.seq = header.value.seq;
            auto wrapper = wireField(root, "payload");
            const evType = wireString(wrapper, "type");
            auto evPayload = wireField(wrapper, "payload");
            if (evType == "session_event")
            {
                auto decoded = decodeWireView!RexSessionEventWire(evPayload);
                if (decoded.hasError)
                    return rexFail!RexIncoming(decoded.error.kind, decoded.error.message);
                in_.event.sessionId = decoded.value.sessionId;
                in_.event.name = decoded.value.event.type;
                in_.event.payload = decoded.value.event.payload;
            }
            else
            {
                in_.event.name = evType.length ? evType.idup : null;
                if (evPayload.kind == JsonKind.object)
                {
                    RexError err;
                    bool decoded = true;
                    switch (evType)
                    {
                        case "session_view_changed":
                            decoded = decodeEventSessionId!RexSessionViewChangedPayload(
                                evPayload, in_.event.sessionId, err);
                            break;
                        case "block_closed":
                            decoded = decodeEventSessionId!RexBlockClosedPayload(
                                evPayload, in_.event.sessionId, err);
                            break;
                        case "session_destroyed":
                            decoded = decodeEventSessionId!RexSessionDestroyedPayload(
                                evPayload, in_.event.sessionId, err);
                            break;
                        case "block_event":
                            decoded = decodeEventSessionId!RexBlockEventPayload(
                                evPayload, in_.event.sessionId, err);
                            break;
                        case "session_created":
                            decoded = decodeEventSessionId!RexSessionCreatedPayload(
                                evPayload, in_.event.sessionId, err);
                            break;
                        case "session_moved":
                        case "session_label_changed":
                            decoded = decodeEventSessionId!RexSessionRefPayload(
                                evPayload, in_.event.sessionId, err);
                            break;
                        default:
                        {
                            // Unknown event: do not apply a known payload schema.
                            auto p = decodeWireView!RexLenientSessionRefWire(evPayload);
                            if (p.hasValue)
                                in_.event.sessionId = p.value.sessionId;
                            break;
                        }
                    }
                    if (!decoded)
                        return rexFail!RexIncoming(err.kind, err.message);
                }
                if (evPayload.kind != JsonKind.none)
                {
                    auto owned = ownJson(evPayload);
                    if (owned.hasError)
                        return rexFail!RexIncoming(owned.error.kind, owned.error.message);
                    in_.event.payload = owned.value;
                }
                else
                    in_.event.payload = JSONValue.init;
            }
            queued ~= in_.event;
            return RexResult!RexIncoming(in_);
        }
        if (type == "welcome")
            return rexFail!RexIncoming(RexErrorKind.protocol, "the server sent a second welcome");
        return RexResult!RexIncoming(RexIncoming(RexIncoming.Kind.none));
    }

    /// Takes and clears the queued events.
    RexEvent[] takeEvents() @system
    {
        auto out_ = queued;
        queued = null;
        return out_;
    }
}

/// A live control connection. It belongs to the loop of its client: any fiber there
/// may send requests, and the answers find their way back by id.
class RexControl
{
    RexControlCore core;
    RexEndpoint endpoint;
    string reconnectToken;
    int timeoutMs = 8000;

    /// Is set when events arrive and when the connection ends. Replace it to
    /// wait for more than that; `nextEvents` consumes it.
    AutoResetEvent* activity;

    /// Learns of a `post` that the server refused.
    void delegate(string method, RexError) onRefused;

    private RexClient* client;
    private RexSocket socket;
    private RexSshLease ssh; // held while the connection is open
    private AutoResetEvent ownActivity;
    private bool isOver, isClosed;
    private RexError end;
    private Scope!Sched* reading;
    private ManualResetEvent readerDone;
    private Awaited* awaited;
    private Posted[] posted;
    private ManualResetEvent postedRoom; // is set while there is room, for who waits for it
    private AutoResetEvent postedFull;

    // A request whose fiber waits for the answer. It lives on that fiber's stack.
    private static struct Awaited
    {
        string id;
        RexReply reply;
        bool isAnswered;
        AutoResetEvent ready;
        Awaited* next;
    }

    // A request that nobody waits for.
    private static struct Posted
    {
        string id, method;
        MonoTime deadline;
    }

    /// Connects, handshakes and reads the WELCOME, all within `timeoutMs`. What SSH
    /// needs before that has limits of its own, because it may have to ask the user, at `desk`.
    static RexResult!RexControl connect(ref RexClient client, const ref RexEndpoint endpoint,
        string label = null, string versionText = "dev", string reconnectToken = null,
        int timeoutMs = 8000, string platform = null, RexSshDesk desk = null) @system
    {
        if (platform.length == 0)
        {
            version (OSX) platform = "macos";
            else version (Android) platform = "android";
            else version (Posix) platform = "linux";
            else version (Windows) platform = "windows";
            else platform = "other";
        }
        RexHelloOptions opts;
        opts.client = RexClientInfo("app", platform, "sparkles:terminal", versionText, label);
        opts.reconnectToken = reconnectToken;
        auto hello = RexControlCore.hello(opts);
        if (hello.hasError)
            return rexFail!RexControl(hello.error.kind, hello.error.message);

        auto ctl = new RexControl;
        ctl.client = &client;
        ctl.activity = &ctl.ownActivity;
        ctl.endpoint = endpoint;
        ctl.timeoutMs = timeoutMs;
        if (endpoint.scheme == RexScheme.ssh)
        {
            const unreachable = reachOverSsh(client, endpoint, timeoutMs, desk, ctl.ssh);
            if (unreachable != RexError.init)
                return rexFail!RexControl(unreachable.kind, unreachable.message);
        }
        auto why = RexError(RexErrorKind.timeout, "the connection timed out");
        const isComplete = within(client, timeoutMs.msecs, { why = ctl.open(hello.value); });
        if (why == RexError.init && isComplete && !client.lifetime.trySpawn(&ctl.receiveAll))
            why = RexError(RexErrorKind.unavailable, "too many Rex connections");
        if (why == RexError.init && isComplete)
            return RexResult!RexControl(ctl);
        destroy(ctl.socket);
        ctl.ssh.release();
        if (why == RexError.init || why.kind == RexErrorKind.cancelled)
            why = RexError(RexErrorKind.timeout, "the connection timed out");
        return rexFail!RexControl(why.kind, why.message);
    }

    private RexError open(string hello) @system
    {
        auto failed = openSocket(*client, endpoint, rexControlPath, rexControlSubprotocol, socket);
        if (failed != RexError.init)
            return failed;
        auto sent = socket.sendText(hello);
        if (sent.hasError)
            return rexErrorOf(sent.error);
        auto message = socket.receiveMessage(maximum: 1_048_576);
        if (message.hasError)
            return rexErrorOf(message.error);
        if (message.value.type != WsType.text)
            return RexError(RexErrorKind.protocol, "the control welcome was not text");
        auto accepted = RexControlCore.accept(message.value.text);
        if (accepted.hasError)
            return accepted.error;
        core = accepted.value;
        reconnectToken = core.welcome.reconnectToken;
        return RexError.init;
    }

    // The fiber that receives, until the connection ends.
    private void receiveAll() @system
    {
        scope (exit)
            readerDone.set();
        inScope(client.executor, (ref sc) {
            reading = &sc;
            scope (exit)
                reading = null;
            if (!sc.trySpawn(&watchPosted))
                fail(RexError(RexErrorKind.unavailable, "too many Rex connections"));
            while (!isOver)
            {
                auto message = socket.receiveMessage(maximum: core.welcome.maxMessageBytes);
                if (message.hasError)
                    fail(rexErrorOf(message.error));
                else if (message.value.type == WsType.text)
                    take(message.value.text);
            }
        });
    }

    // The fiber that ends the connection when no room comes back in time (TRX9).
    // `post` cannot: it waits only when there is one request more.
    private void watchPosted() @system
    {
        while (!isOver)
        {
            const isFull = posted.length >= rexMaxPosted;
            if (isFull && posted[0].deadline <= MonoTime.currTime)
                return fail(RexError(RexErrorKind.timeout, "the server stopped answering"));
            if (postedFull.waitUntil(isFull ? posted[0].deadline : MonoTime.max, true) == WaitStatus.cancelled)
                return;
        }
    }

    private void take(scope const(char)[] text) @system
    {
        auto in_ = core.receive(text);
        if (in_.hasError)
            return fail(in_.error);
        if (in_.value.kind == RexIncoming.Kind.event)
            activity.set();
        else if (in_.value.kind == RexIncoming.Kind.reply)
            answer(in_.value.reply);
    }

    private void answer(RexReply reply) @system
    {
        for (auto a = awaited; a !is null; a = a.next)
            if (a.id == reply.id)
            {
                a.reply = reply;
                a.isAnswered = true;
                return a.ready.set();
            }
        foreach (i, p; posted)
            if (p.id == reply.id)
            {
                posted = posted[0 .. i] ~ posted[i + 1 .. $];
                postedRoom.set();
                if (!reply.ok && onRefused !is null)
                    onRefused(p.method, reply.error);
                return;
            }
        // The answer to a request that timed out.
    }

    // Ends the connection for everyone who uses it.
    private void fail(RexError why) @system
    {
        if (isOver)
            return;
        isOver = true;
        end = why;
        for (auto a = awaited; a !is null; a = a.next)
            a.ready.set();
        postedRoom.set();
        activity.set();
        if (reading !is null)
            reading.cancel();
    }

    /// Whether the connection has ended.
    bool hasEnded() const @safe pure nothrow @nogc
        => isOver;

    /// Sends a request and waits for its response. Events that come meanwhile queue up.
    RexResult!RexReply request(string method, JSONValue payload = JSONValue.init) @system
    {
        string id;
        auto text = core.makeRequest(method, payload, id);
        if (text.hasError)
            return rexFail!RexReply(text.error.kind, text.error.message);
        return requestText(id, text.value);
    }

    /// ditto — a typed request payload encoded by Wired.
    RexResult!RexReply request(Payload)(string method, Payload payload) @system
    {
        string id;
        auto text = core.makeRequest(method, payload, id);
        if (text.hasError)
            return rexFail!RexReply(text.error.kind, text.error.message);
        return requestText(id, text.value);
    }

    private RexResult!RexReply requestText(string id, string text) @system
    {
        if (isOver)
            return rexFail!RexReply(end.kind, end.message);
        const deadline = MonoTime.currTime + timeoutMs.msecs;
        Awaited mine;
        mine.id = id;
        mine.next = awaited;
        awaited = &mine;
        scope (exit)
            forget(&mine);
        const why = sendBy(deadline, text);
        if (why != RexError.init)
            return rexFail!RexReply(why.kind, why.message);
        const status = mine.ready.waitUntil(deadline, true);
        if (!mine.isAnswered)
        {
            if (isOver)
                return rexFail!RexReply(end.kind, end.message);
            return status == WaitStatus.cancelled
                ? rexFail!RexReply(RexErrorKind.cancelled, "the request was given up")
                : rexFail!RexReply(RexErrorKind.timeout, "the request timed out");
        }
        if (!mine.reply.ok)
            return rexFail!RexReply(mine.reply.error.kind, mine.reply.error.message,
                mine.reply.error.code, mine.reply.error.status);
        return RexResult!RexReply(mine.reply);
    }

    private void forget(Awaited* a) @system
    {
        auto place = &awaited;
        while (*place !is a)
            place = &(*place).next;
        *place = a.next;
    }

    private RexError sendBy(MonoTime deadline, string text) @system
    {
        auto why = RexError(RexErrorKind.timeout, "the request timed out");
        const now = MonoTime.currTime;
        const isComplete = deadline > now && within(*client, deadline - now, {
            auto sent = socket.sendText(text);
            why = sent.hasError ? rexErrorOf(sent.error) : RexError.init;
        });
        if (why.kind == RexErrorKind.cancelled && !isCancelled)
            return RexError(RexErrorKind.timeout, "the request timed out");
        return why;
    }

    private bool isCancelled() @system
        => checkCancellation(client.executor).hasError;

    /**
    Sends a request and does not wait for its answer, unless $(LREF rexMaxPosted)
    others are unanswered. The server receives requests in the order of the calls; it
    also $(I executes) `block.event` and `client.key` in that order (TRX9).

    When the oldest one is unanswered for `timeoutMs` and $(LREF rexMaxPosted) are,
    the connection ends, also if nobody sends another one.
    */
    RexResult!void post(Payload)(string method, Payload payload) @system
    {
        string id;
        auto text = core.makeRequest(method, payload, id);
        if (text.hasError)
            return rexFail!void(text.error.kind, text.error.message);
        while (!isOver && posted.length >= rexMaxPosted)
        {
            postedRoom.reset();
            if (postedRoom.waitUntil(MonoTime.max, true) == WaitStatus.cancelled)
                return rexFail!void(RexErrorKind.cancelled, "the request was given up");
        }
        if (isOver)
            return rexFail!void(end.kind, end.message);
        const deadline = MonoTime.currTime + timeoutMs.msecs;
        posted ~= Posted(id, method, deadline);
        if (posted.length == rexMaxPosted)
            postedFull.set();
        auto sent = socket.sendText(text.value);
        if (!sent.hasError)
            return RexResult!void();
        const why = rexErrorOf(sent.error);
        foreach (i, p; posted)
            if (p.id == id)
            {
                posted = posted[0 .. i] ~ posted[i + 1 .. $];
                postedRoom.set();
                break;
            }
        return rexFail!void(why.kind, why.message);
    }

    /// Lists the sessions and attaches to those that `args` names.
    RexResult!(RexSequenced!RexBootstrapResult) bootstrap(RexBootstrapRequest args) @system
        => sequenced!parseBootstrap(request("session.bootstrap", args));

    /// Attaches to a session.
    RexResult!(RexSequenced!RexAttachResult) attach(string sessionId) @system
        => sequenced!parseAttach(request("session.attach", RexSessionAttachRequest(sessionId)));

    /// Requests the server's session list.
    RexResult!(RexSequenced!(RexSessionInfo[])) sessionList() @system
        => sequenced!parseSessionList(request("session.list", RexSessionListRequest()));

    /// Requests one session's view.
    RexResult!(RexSequenced!RexSessionView) sessionView(string sessionId) @system
        => sequenced!parseView(request("session.view", RexSessionViewRequest(sessionId)));

    // A response that does not decode has no sequence either.
    private static auto sequenced(alias parse)(RexResult!RexReply reply) @system
    {
        alias T = typeof(parse(JSONValue.init).value);
        if (reply.hasError)
            return err!(RexSequenced!T)(reply.error);
        auto parsed = parse(reply.value.payload);
        if (parsed.hasError)
            return err!(RexSequenced!T)(parsed.error);
        return RexResult!(RexSequenced!T)(RexSequenced!T(reply.value.seq, parsed.value));
    }

    /**
    Waits until events have arrived and takes them. It returns none when `until` has
    passed or someone else set $(LREF activity), and fails once the connection has
    ended and every event is taken.
    */
    RexResult!(RexEvent[]) nextEvents(MonoTime until = MonoTime.max) @system
    {
        auto status = WaitStatus.ok;
        if (core.queued.length == 0 && !isOver)
            status = activity.waitUntil(until, true);
        if (core.queued.length)
            return RexResult!(RexEvent[])(core.takeEvents());
        if (isOver)
            return rexFail!(RexEvent[])(end.kind, end.message);
        if (status == WaitStatus.cancelled)
            return rexFail!(RexEvent[])(RexErrorKind.cancelled, "the wait was given up");
        return RexResult!(RexEvent[])(null);
    }

    /// Takes the queued events without waiting.
    RexEvent[] takeEvents() @system
        => core.takeEvents();

    /// Says goodbye and drops the connection, also for a cancelled fiber. No other
    /// fiber may use it any more.
    void close() @system
    {
        if (isClosed)
            return;
        isClosed = true;
        if (!isOver)
            closeSocket(*client, socket);
        fail(RexError(RexErrorKind.closed, "the control connection is closed"));
        readerDone.wait();
        destroy(socket);
        ssh.release();
    }

    /// The server's limits and negotiated API revision.
    const(RexWelcome)* welcome() const @safe pure nothrow @nogc
        => core is null ? null : &core.welcome;
}

// Tests.

private string welcomeJson()
{
    return `{"type":"welcome","protocol":"rex.control.v1","api_revision":64,"api_server_revision":64,"api_min_revision":0,"limits":{"max_message_bytes":65536},"client":{"id":"client:1","reconnect_token":"secret","resumed":false},"features":[]}`;
}

@("rex.control.helloNamesRevisionAndFits")
@system unittest
{
    import sparkles.rex.json : decodeWire;
    import sparkles.wired.json : JsonKind, JsonValue, parseJsonDocument;

    RexHelloOptions opts;
    opts.client = RexClientInfo("app", "linux", "sparkles:terminal", "1.0", "laptop");
    auto hello = RexControlCore.hello(opts);
    assert(hello.hasValue, hello.error.toString);
    auto parsed = parseJsonDocument(hello.value);
    assert(parsed.hasValue);
    auto root = parsed.document.root;
    assert(root.kind == JsonKind.object);
    assert(wireString(root, "type") == "hello");
    assert(wireULong(root, "api_revision") == 64);
    assert(wireULong(root, "api_min_revision") == 0);
    auto client = wireField(root, "client");
    assert(wireString(client, "name") == "sparkles:terminal");
    assert(wireString(client, "platform") == "linux");
    assert(wireField(root, "reconnect_token").kind == JsonKind.none);

    opts.client.label = new char[600].idup;
    assert(RexControlCore.hello(opts).hasError);
}

@("rex.control.acceptAndDemultiplex")
@system unittest
{
    import sparkles.rex.json : decodeWire;
    import sparkles.wired.json : parseJsonDocument;

    auto core = RexControlCore.accept(welcomeJson());
    assert(core.hasValue, core.error.toString);
    assert(core.value.welcome.protocol == "rex.control.v1");
    assert(core.value.welcome.apiRevision == 64);
    assert(core.value.welcome.maxMessageBytes == 65536);
    assert(core.value.welcome.clientId == "client:1");
    assert(core.value.welcome.reconnectToken == "secret");

    auto notWelcome = RexControlCore.accept(`{"type":"event","seq":1,"payload":{"type":"x","payload":{}}}`);
    assert(notWelcome.hasError && notWelcome.error.kind == RexErrorKind.protocol);
    auto badProto = RexControlCore.accept(welcomeJson().replace("rex.control.v1", "nope"));
    assert(badProto.hasError);

    string id;
    auto req = core.value.makeRequest("session.view", JSONValue(["session_id": "session:1"]), id);
    assert(req.hasValue, req.error.toString);
    auto reqDoc = parseJsonDocument(req.value);
    assert(reqDoc.hasValue);
    auto reqRoot = reqDoc.document.root;
    assert(wireString(reqRoot, "type") == "request" && wireString(reqRoot, "id") == id);
    assert(wireString(reqRoot, "method") == "session.view");
    assert(wireString(wireField(reqRoot, "payload"), "session_id") == "session:1");

    // An event queues; the response matches its id and carries the seq.
    auto ev = core.value.receive(`{"type":"event","seq":3,"payload":{"type":"session_event","payload":{"session_id":"session:1","event":{"type":"block_closed","payload":{"block_id":"block:1"}}}}}`);
    assert(ev.hasValue && ev.value.kind == RexIncoming.Kind.event);
    assert(ev.value.event.seq == 3 && ev.value.event.sessionId == "session:1");
    assert(ev.value.event.name == "block_closed");
    auto evPayload = decodeWire!RexBlockClosedPayload(ev.value.event.payload);
    assert(evPayload.hasValue && evPayload.value.blockId == "block:1");
    auto resp = core.value.receive(`{"type":"response","id":"` ~ id ~ `","seq":3,"payload":{"revision":9}}`);
    assert(resp.hasValue && resp.value.kind == RexIncoming.Kind.reply);
    assert(resp.value.reply.id == id && resp.value.reply.seq == 3 && resp.value.reply.ok);
    assert(resp.value.reply.payload["revision"].integer == 9);
    assert(core.value.takeEvents().length == 1);
    assert(core.value.takeEvents().length == 0);

    auto err = core.value.receive(`{"type":"response","id":"x","seq":0,"error":{"code":"session_not_found","message":"no such session","status":404}}`);
    assert(err.hasValue && !err.value.reply.ok);
    assert(err.value.reply.error.kind == RexErrorKind.api
        && err.value.reply.error.code == "session_not_found" && err.value.reply.error.status == 404);
}

@("rex.control.wireFixturesUnknownAndDefaults")
@system unittest
{
    // Missing limits is a protocol error; unknown fields and events are ignored.
    auto missingLimits = RexControlCore.accept(`{"type":"welcome","protocol":"rex.control.v1","future":{"x":1}}`);
    assert(missingLimits.hasError && missingLimits.error.kind == RexErrorKind.protocol);
    auto core = RexControlCore.accept(`{"type":"welcome","protocol":"rex.control.v1","limits":{"max_message_bytes":65536},"future":{"x":1}}`);
    assert(core.hasValue, core.error.toString);
    assert(core.value.welcome.maxMessageBytes == 65536);
    assert(core.value.welcome.clientId is null);

    auto unknown = core.value.receive(`{"type":"event","seq":4,"payload":{"type":"future_event","payload":{"session_id":"s1","extra":true}}}`);
    assert(unknown.hasValue && unknown.value.kind == RexIncoming.Kind.event);
    assert(unknown.value.event.name == "future_event");
    assert(unknown.value.event.sessionId == "s1");
    assert(unknown.value.event.payload["extra"].type == JSONType.true_);
    auto unknownBadSession = core.value.receive(`{"type":"event","seq":6,"payload":{"type":"future_event2","payload":{"session_id":7,"extra":true}}}`);
    assert(unknownBadSession.hasValue && unknownBadSession.value.kind == RexIncoming.Kind.event);
    assert(unknownBadSession.value.event.sessionId is null);
    assert(unknownBadSession.value.event.payload["extra"].type == JSONType.true_);
    auto unknownArray = core.value.receive(`{"type":"event","seq":7,"payload":{"type":"future_event3","payload":[1,2]}}`);
    assert(unknownArray.hasValue && unknownArray.value.kind == RexIncoming.Kind.event);
    assert(unknownArray.value.event.sessionId is null);
    assert(unknownArray.value.event.payload.type == JSONType.array);
    auto viewChanged = core.value.receive(`{"type":"event","seq":8,"payload":{"type":"session_view_changed","payload":{"session_id":"s2","revision":5}}}`);
    assert(viewChanged.hasValue && viewChanged.value.event.name == "session_view_changed");
    assert(viewChanged.value.event.sessionId == "s2");
    auto closed = core.value.receive(`{"type":"event","seq":9,"payload":{"type":"block_closed","payload":{"session_id":"s3","block_id":"b2"}}}`);
    assert(closed.hasValue && closed.value.event.sessionId == "s3");
    auto destroyed = core.value.receive(`{"type":"event","seq":10,"payload":{"type":"session_destroyed","payload":{"session_id":"s4"}}}`);
    assert(destroyed.hasValue && destroyed.value.event.sessionId == "s4");
    auto blockEv = core.value.receive(`{"type":"event","seq":11,"payload":{"type":"block_event","payload":{"session_id":"s5","block_id":"b3","creator_name":"com.superlogical.terminal","name":"title_changed","payload":{"title":"t"}}}}`);
    assert(blockEv.hasValue && blockEv.value.event.sessionId == "s5");
    auto reported = decodeWire!RexBlockEventPayload(blockEv.value.event.payload).value;
    assert(reported.blockId == "b3" && reported.isOfTerminal && reported.name == "title_changed");
    assert(decodeWire!RexTitleChangedPayload(reported.payload).value.title == "t");
    auto created = core.value.receive(`{"type":"event","seq":12,"payload":{"type":"session_created","payload":{"session":{"session_id":"s6","label":"new"}}}}`);
    assert(created.hasValue && created.value.event.sessionId == "s6");

    auto direct = core.value.receive(`{"type":"event","seq":5,"payload":{"type":"block_closed","payload":{"block_id":"b1"}}}`);
    assert(direct.hasValue && direct.value.event.name == "block_closed");
    auto p = decodeWire!RexBlockClosedPayload(direct.value.event.payload);
    assert(p.hasValue && p.value.blockId == "b1");

    // Malformed required fields and integer bounds map to protocol errors.
    auto badRequired = core.value.receive(`{"type":"event","seq":"nope","payload":{"type":"x"}}`);
    assert(badRequired.hasError && badRequired.error.kind == RexErrorKind.protocol);
    auto badRange = RexControlCore.accept(`{"type":"welcome","protocol":"rex.control.v1","api_revision":4294967296,"limits":{"max_message_bytes":65536}}`);
    assert(badRange.hasError && badRange.error.kind == RexErrorKind.protocol);
    auto tooNew = RexControlCore.accept(`{"type":"welcome","protocol":"rex.control.v1","api_revision":65,"limits":{"max_message_bytes":65536}}`);
    assert(tooNew.hasError && tooNew.error.kind == RexErrorKind.protocol);
    auto minOk = RexControlCore.accept(`{"type":"welcome","protocol":"rex.control.v1","api_revision":0,"limits":{"max_message_bytes":65536}}`);
    assert(minOk.hasValue, minOk.error.toString);
    auto zeroLimit = RexControlCore.accept(`{"type":"welcome","protocol":"rex.control.v1","limits":{"max_message_bytes":0}}`);
    assert(zeroLimit.hasError);
}

@("rex.control.rejectedHandshakeClosesTransport")
@serial @system unittest
{
    version (linux)
    {
        import core.memory : GC;
        import core.thread : Thread;
        import std.file : dirEntries, SpanMode;
        import std.range : walkLength;
        import sparkles.rex.endpoint : RexEndpoint;
        import sparkles.rex.mock_server : MockRexServer;

        ulong openFds() @system
            => dirEntries("/proc/self/fd", SpanMode.shallow).walkLength;

        RexLoop.common.run((ref client) {}); // the loop's own descriptors stay
        const before = openFds();
        auto server = new MockRexServer(false);
        server.badControlWelcome = true;
        scope (exit) server.stop();
        auto ep = RexEndpoint.parse(server.endpoint);
        assert(ep.hasValue);
        RexLoop.common.run((ref client) {
            foreach (_; 0 .. 12)
            {
                auto r = RexControl.connect(client, ep.value, "test", "dev", null, 1000);
                assert(r.hasError);
            }
            foreach (_; 0 .. 6)
            {
                auto r = RexControl.connect(client, ep.value, new char[600].idup, "dev", null, 1000);
                assert(r.hasError);
            }
        });
        server.stop();
        Thread.sleep(50.msecs);
        GC.collect();
        const after = openFds();
        assert(after <= before + 2, text("rejected control handshakes leaked sockets: ", before, " before, ", after, " after"));
    }
}

@("rex.control.requestDeadlineHoldsWhileEventsArrive")
@serial @system unittest
{
    version (linux)
    {
        import core.time : MonoTime, msecs;
        import sparkles.rex.endpoint : RexEndpoint;
        import sparkles.rex.mock_server : MockRexServer;

        auto server = new MockRexServer(false);
        server.stallListWithEvents = true;
        scope (exit) server.stop();
        auto ep = RexEndpoint.parse(server.endpoint);
        assert(ep.hasValue);
        RexLoop.common.run((ref client) {
            auto ctl = RexControl.connect(client, ep.value, "test", "dev", null, 400);
            assert(ctl.hasValue, ctl.error.toString);
            scope (exit) ctl.value.close();
            const started = MonoTime.currTime;
            auto r = ctl.value.sessionList();
            const elapsed = MonoTime.currTime - started;
            assert(r.hasError && r.error.kind == RexErrorKind.timeout);
            assert(elapsed < 1500.msecs,
                "the request outlived its deadline while events arrived");
        });
    }
}

@("rex.control.pingsRespectRequestDeadline")
@serial @system unittest
{
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    RexLoop.common.run((ref client) {
        auto conn = RexControl.connect(client, ep.value);
        assert(conn.hasValue, conn.error.toString);
        scope (exit) conn.value.close();
        conn.value.timeoutMs = 150;
        const started = MonoTime.currTime;
        auto r = conn.value.request("test.pingBurst", RexEmptyArgs());
        assert(r.hasError && r.error.kind == RexErrorKind.timeout);
        assert(MonoTime.currTime - started < 400.msecs, "pings extended the request deadline");
    });
}

@("rex.control.eventAtTimeoutSurvivesExactlyOnce")
@serial @system unittest
{
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    RexLoop.common.run((ref client) {
        auto conn = RexControl.connect(client, ep.value);
        assert(conn.hasValue, conn.error.toString);
        scope (exit) conn.value.close();
        conn.value.timeoutMs = 30;
        auto r = conn.value.request("test.lateEvent", RexEmptyArgs());
        assert(r.hasError && r.error.kind == RexErrorKind.timeout);
        auto events = conn.value.takeEvents();
        foreach (_; 0 .. 3)
        {
            auto polled = conn.value.nextEvents(MonoTime.currTime + 100.msecs);
            assert(polled.hasValue, polled.error.toString);
            events ~= polled.value;
        }
        assert(events.length == 1 && events[0].seq == 5);
    });
}

/// TRX9: the limit and the time end the connection, with and without another
/// request that waits for room.
@("rex.control.endsWhenTheLastRoomStaysTaken")
@serial @system unittest
{
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer;
    server.withholdInputReplies = true;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    foreach (extra; 0 .. 2)
        RexLoop.common.run((ref client) {
            auto conn = RexControl.connect(client, ep.value);
            assert(conn.hasValue, conn.error.toString);
            scope (exit) conn.value.close();
            conn.value.timeoutMs = 150;
            // Not asserted: on a slow machine the time may be over before the last one.
            foreach (_; 0 .. rexMaxPosted)
                cast(void) conn.value.post("block.event", RexEmptyArgs());
            foreach (_; 0 .. extra)
                assert(conn.value.post("block.event", RexEmptyArgs()).hasError, "there was no room");
            auto ended = conn.value.nextEvents(MonoTime.currTime + 3000.msecs);
            assert(ended.hasError && ended.error.kind == RexErrorKind.timeout, "the connection stayed open");
            assert(conn.value.hasEnded);
        });
}

/// TRX9: with room for another one, an unanswered request ends nothing.
@("rex.control.staysWhenRoomComesBack")
@serial @system unittest
{
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer;
    server.withholdInputReplies = true;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    RexLoop.common.run((ref client) {
        auto conn = RexControl.connect(client, ep.value);
        assert(conn.hasValue, conn.error.toString);
        scope (exit) conn.value.close();
        conn.value.timeoutMs = 1500;
        foreach (_; 0 .. rexMaxPosted - 1)
            assert(!conn.value.post("block.event", RexEmptyArgs()).hasError);
        // The mock answers the last one, whatever its method is.
        assert(!conn.value.post("test.answered", RexEmptyArgs()).hasError);
        const last = MonoTime.currTime;
        while (MonoTime.currTime < last + 1700.msecs)
            assert(!conn.value.nextEvents(last + 1700.msecs).hasError, "the connection ended");
        assert(!conn.value.hasEnded);
    });
}

@("rex.control.rejectBinaryBeforeWelcome")
@serial @system unittest
{
    import sparkles.rex.mock_server : MockRexServer;

    auto server = new MockRexServer;
    server.binaryBeforeWelcome = true;
    scope (exit) server.stop();
    auto ep = RexEndpoint.parse(server.endpoint);
    RexLoop.common.run((ref client) {
        auto conn = RexControl.connect(client, ep.value);
        scope (exit) if (conn.hasValue) conn.value.close();
        assert(conn.hasError && conn.error.kind == RexErrorKind.protocol);
    });
}
