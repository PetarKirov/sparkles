/**
The Rex control connection: HELLO/WELCOME, correlated requests, events and
their sequence ordering.

$(LREF RexControlCore) is the pure state machine; $(LREF RexControl) adds the
WebSocket I/O. A response carries the `seq` of the last event queued before the
request started: the caller applies the response first, then skips queued
events with `seq <= response.seq`, and applies later events. The core queues
every event it receives so the caller can do that in order.
*/
module sparkles.rex.control;

import core.time : MonoTime, msecs;
import std.conv : to;
import std.json : JSONType, JSONValue;
import std.string : replace;

import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.errors : RexError, RexErrorKind, RexResult, rexFail;
import sparkles.rex.json;
import sparkles.rex.transport : connectEndpoint;
import sparkles.rex.view;
import sparkles.rex.websocket : WebSocket, WebSocketKind, rexControlSubprotocol;
import sparkles.rex.stream : rexPollIntervalMs;

/// The control API revision this client speaks.
enum uint rexApiRevision = 64;
/// The oldest control API revision this client accepts.
enum uint rexMinApiRevision = 0;
/// The control endpoint's path.
enum string rexControlPath = "/api/control";
/// The data endpoint's path.
enum string rexDataPath = "/api/data";
/// The largest hello the server accepts, in bytes.
enum size_t rexMaxHelloBytes = 512;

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

/// What one received text message was.
struct RexIncoming
{
    enum Kind : ubyte { none, reply, event, welcome }
    Kind kind;
    RexReply reply;
    RexEvent event;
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
        JSONValue root = JSONValue.emptyObject;
        root["type"] = JSONValue("hello");
        root["api_revision"] = JSONValue(opts.apiRevision);
        root["api_min_revision"] = JSONValue(opts.apiMinRevision);
        JSONValue client = JSONValue.emptyObject;
        if (opts.client.kind.length)
            client["kind"] = JSONValue(opts.client.kind);
        if (opts.client.platform.length)
            client["platform"] = JSONValue(opts.client.platform);
        if (opts.client.name.length)
            client["name"] = JSONValue(opts.client.name);
        if (opts.client.versionText.length)
            client["version"] = JSONValue(opts.client.versionText);
        if (opts.client.label.length)
            client["label"] = JSONValue(opts.client.label);
        root["client"] = client;
        if (opts.reconnectToken.length)
            root["reconnect_token"] = JSONValue(opts.reconnectToken);
        string text = root.toString();
        if (text.length >= rexMaxHelloBytes)
            return rexFail!string(RexErrorKind.config,
                "the hello is " ~ text.length.to!string ~ " bytes; the server accepts less than " ~ rexMaxHelloBytes.to!string);
        return RexResult!string(text);
    }

    /// Reads the server's first message, which must be a WELCOME.
    static RexResult!RexControlCore accept(scope const(char)[] text) @system
    {
        auto parsed = parseJson(text);
        if (parsed.hasError)
            return rexFail!RexControlCore(parsed.error.kind, parsed.error.message);
        auto root = parsed.value;
        if (jsonString(root, "type") != "welcome")
            return rexFail!RexControlCore(RexErrorKind.protocol, "the first message was not a welcome");
        auto core = new RexControlCore;
        core.welcome.protocol = jsonString(root, "protocol");
        if (core.welcome.protocol != rexControlSubprotocol)
            return rexFail!RexControlCore(RexErrorKind.protocol,
                "unexpected control protocol: " ~ core.welcome.protocol);
        core.welcome.apiRevision = cast(uint) jsonULong(root, "api_revision");
        core.welcome.apiServerRevision = cast(uint) jsonULong(root, "api_server_revision");
        core.welcome.apiMinRevision = cast(uint) jsonULong(root, "api_min_revision");
        auto limits = jsonField(root, "limits");
        const max = jsonULong(limits, "max_message_bytes", 1_048_576);
        if (max == 0)
            return rexFail!RexControlCore(RexErrorKind.protocol, "the server's max_message_bytes is zero");
        core.welcome.maxMessageBytes = cast(size_t) max;
        auto client = jsonField(root, "client");
        if (client.type == JSONType.object)
        {
            core.welcome.clientId = jsonString(client, "id");
            core.welcome.reconnectToken = jsonString(client, "reconnect_token");
            core.welcome.resumed = jsonBool(client, "resumed");
        }
        core.welcome.features = jsonStrings(root, "features");
        core.accepted = true;
        return RexResult!RexControlCore(core);
    }

    /// Builds a request text and returns its id and text.
    RexResult!string makeRequest(string method, JSONValue payload, out string id) @system
    {
        if (!accepted)
            return rexFail!string(RexErrorKind.protocol, "the control connection has no welcome yet");
        id = nextId.to!string;
        nextId++;
        JSONValue root = JSONValue.emptyObject;
        root["type"] = JSONValue("request");
        root["id"] = JSONValue(id);
        root["method"] = JSONValue(method);
        root["payload"] = payload.type == JSONType.null_ ? JSONValue.emptyObject : payload;
        string text = root.toString();
        if (text.length > welcome.maxMessageBytes)
            return rexFail!string(RexErrorKind.tooLarge, "the request exceeds the server's message limit");
        return RexResult!string(text);
    }

    /// Feeds one text message from the server.
    RexResult!RexIncoming receive(scope const(char)[] text) @system
    {
        auto parsed = parseJson(text);
        if (parsed.hasError)
            return rexFail!RexIncoming(parsed.error.kind, parsed.error.message);
        auto root = parsed.value;
        const type = jsonString(root, "type");
        if (type == "response")
        {
            RexIncoming in_;
            in_.kind = RexIncoming.Kind.reply;
            in_.reply.id = jsonString(root, "id");
            in_.reply.seq = jsonULong(root, "seq");
            auto err = jsonField(root, "error");
            if (err.type == JSONType.object)
            {
                in_.reply.ok = false;
                in_.reply.error = RexError(RexErrorKind.api,
                    jsonString(err, "message"), jsonString(err, "code"),
                    cast(int) jsonLong(err, "status"));
            }
            else
            {
                auto payload = jsonField(root, "payload");
                in_.reply.payload = payload.type == JSONType.null_ ? JSONValue.emptyObject : payload;
            }
            return RexResult!RexIncoming(in_);
        }
        if (type == "event")
        {
            RexIncoming in_;
            in_.kind = RexIncoming.Kind.event;
            in_.event.seq = jsonULong(root, "seq");
            auto ev = jsonField(root, "payload");
            const evType = jsonString(ev, "type");
            auto evPayload = jsonField(ev, "payload");
            if (evType == "session_event")
            {
                in_.event.sessionId = jsonString(evPayload, "session_id");
                auto inner = jsonField(evPayload, "event");
                in_.event.name = jsonString(inner, "type");
                in_.event.payload = jsonField(inner, "payload");
            }
            else
            {
                in_.event.name = evType;
                in_.event.payload = evPayload;
                in_.event.sessionId = jsonString(evPayload, "session_id");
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

/// A live control connection.
class RexControl
{
    RexControlCore core;
    WebSocket ws;
    RexEndpoint endpoint;
    string reconnectToken;
    int timeoutMs = 8000;

    /// Connects, handshakes and reads the WELCOME.
    static RexResult!RexControl connect(const ref RexEndpoint endpoint,
        string label = null, string versionText = "dev", string reconnectToken = null,
        int timeoutMs = 8000, string platform = null) @system
    {
        auto stream = connectEndpoint(endpoint, timeoutMs);
        if (stream.hasError)
            return rexFail!RexControl(stream.error.kind, stream.error.message);
        auto ws = WebSocket.connect(stream.value, endpoint.hostHeader(), rexControlPath,
            rexControlSubprotocol, 1_048_576);
        if (ws.hasError)
            return rexFail!RexControl(ws.error.kind, ws.error.message);

        auto ctl = new RexControl;
        ctl.ws = ws.value;
        ctl.endpoint = endpoint;
        ctl.timeoutMs = timeoutMs;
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
        auto sent = ctl.ws.sendText(hello.value);
        if (sent.hasError)
            return rexFail!RexControl(sent.error.kind, sent.error.message);

        // The server must answer with WELCOME within the connect timeout.
        auto deadline = MonoTime.currTime + timeoutMs.msecs;
        while (true)
        {
            auto msg = ctl.ws.recv();
            if (msg.hasError)
            {
                if (msg.error.kind == RexErrorKind.timeout)
                {
                    if (MonoTime.currTime >= deadline)
                        return rexFail!RexControl(RexErrorKind.timeout, "the welcome timed out");
                    continue;
                }
                return rexFail!RexControl(msg.error.kind, msg.error.message);
            }
            if (msg.value.kind == WebSocketKind.close)
                return rexFail!RexControl(RexErrorKind.closed,
                    "the server closed before the welcome (" ~ msg.value.closeCode.to!string ~ ")");
            if (msg.value.kind != WebSocketKind.text)
                continue;
            auto accepted = RexControlCore.accept(cast(const(char)[]) msg.value.data);
            if (accepted.hasError)
                return rexFail!RexControl(accepted.error.kind, accepted.error.message);
            ctl.core = accepted.value;
            ctl.ws.setMaxMessage(ctl.core.welcome.maxMessageBytes);
            ctl.reconnectToken = ctl.core.welcome.reconnectToken;
            ctl.ws.setTimeout(rexPollIntervalMs);
            return RexResult!RexControl(ctl);
        }
    }

    /// Sends a request and waits for its response, queueing interleaved events.
    RexResult!RexReply request(string method, JSONValue payload = JSONValue.init) @system
    {
        string id;
        auto text = core.makeRequest(method, payload, id);
        if (text.hasError)
            return rexFail!RexReply(text.error.kind, text.error.message);
        auto sent = ws.sendText(text.value);
        if (sent.hasError)
            return rexFail!RexReply(sent.error.kind, sent.error.message);
        auto deadline = MonoTime.currTime + timeoutMs.msecs;
        while (true)
        {
            auto msg = ws.recv();
            if (msg.hasError)
            {
                if (msg.error.kind == RexErrorKind.timeout)
                {
                    if (MonoTime.currTime >= deadline)
                        return rexFail!RexReply(RexErrorKind.timeout, "the request timed out");
                    continue;
                }
                return rexFail!RexReply(msg.error.kind, msg.error.message);
            }
            if (msg.value.kind == WebSocketKind.close)
                return rexFail!RexReply(RexErrorKind.closed,
                    "the control connection closed (" ~ msg.value.closeCode.to!string ~ ")");
            if (msg.value.kind != WebSocketKind.text)
                continue;
            auto in_ = core.receive(cast(const(char)[]) msg.value.data);
            if (in_.hasError)
                return rexFail!RexReply(in_.error.kind, in_.error.message);
            if (in_.value.kind == RexIncoming.Kind.reply && in_.value.reply.id == id)
            {
                if (!in_.value.reply.ok)
                    return rexFail!RexReply(in_.value.reply.error.kind,
                        in_.value.reply.error.message, in_.value.reply.error.code,
                        in_.value.reply.error.status);
                return RexResult!RexReply(in_.value.reply);
            }
        }
    }

    /**
    Reads control traffic for one socket timeout period, queueing any events.
    Returns the events received, or a closed/transport error. A timeout with no
    traffic is success with no events.
    */
    RexResult!(RexEvent[]) pollEvents() @system
    {
        auto msg = ws.recv();
        if (msg.hasError)
        {
            if (msg.error.kind == RexErrorKind.timeout)
                return RexResult!(RexEvent[])(null);
            return rexFail!(RexEvent[])(msg.error.kind, msg.error.message);
        }
        if (msg.value.kind == WebSocketKind.close)
            return rexFail!(RexEvent[])(RexErrorKind.closed,
                "the control connection closed (" ~ msg.value.closeCode.to!string ~ ")");
        if (msg.value.kind == WebSocketKind.text)
        {
            auto in_ = core.receive(cast(const(char)[]) msg.value.data);
            if (in_.hasError)
                return rexFail!(RexEvent[])(in_.error.kind, in_.error.message);
        }
        return RexResult!(RexEvent[])(core.takeEvents());
    }

    /// Takes the queued events (without reading the socket).
    RexEvent[] takeEvents() @system
        => core.takeEvents();

    /// Sends a close frame and closes the transport.
    void close() nothrow
    {
        if (ws !is null)
            ws.close();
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
    RexHelloOptions opts;
    opts.client = RexClientInfo("app", "linux", "sparkles:terminal", "1.0", "laptop");
    auto hello = RexControlCore.hello(opts);
    assert(hello.hasValue, hello.error.toString);
    auto parsed = parseJson(hello.value);
    assert(parsed.hasValue);
    assert(jsonString(parsed.value, "type") == "hello");
    assert(jsonULong(parsed.value, "api_revision") == 64);
    assert(jsonULong(parsed.value, "api_min_revision") == 0);
    assert(jsonString(jsonField(parsed.value, "client"), "name") == "sparkles:terminal");
    assert(jsonString(jsonField(parsed.value, "client"), "platform") == "linux");
    assert(!jsonHas(parsed.value, "reconnect_token"));

    opts.client.label = new char[600].idup;
    assert(RexControlCore.hello(opts).hasError);
}

@("rex.control.acceptAndDemultiplex")
@system unittest
{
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
    auto reqJson = parseJson(req.value);
    assert(reqJson.hasValue);
    assert(jsonString(reqJson.value, "type") == "request" && jsonString(reqJson.value, "id") == id);
    assert(jsonString(reqJson.value, "method") == "session.view");
    assert(jsonString(jsonField(reqJson.value, "payload"), "session_id") == "session:1");

    // An event queues; the response matches its id and carries the seq.
    auto ev = core.value.receive(`{"type":"event","seq":3,"payload":{"type":"session_event","payload":{"session_id":"session:1","event":{"type":"block_closed","payload":{"block_id":"block:1"}}}}}`);
    assert(ev.hasValue && ev.value.kind == RexIncoming.Kind.event);
    assert(ev.value.event.seq == 3 && ev.value.event.sessionId == "session:1");
    assert(ev.value.event.name == "block_closed" && jsonString(ev.value.event.payload, "block_id") == "block:1");
    auto resp = core.value.receive(`{"type":"response","id":"` ~ id ~ `","seq":3,"payload":{"revision":9}}`);
    assert(resp.hasValue && resp.value.kind == RexIncoming.Kind.reply);
    assert(resp.value.reply.id == id && resp.value.reply.seq == 3 && resp.value.reply.ok);
    assert(jsonULong(resp.value.reply.payload, "revision") == 9);
    assert(core.value.takeEvents().length == 1);
    assert(core.value.takeEvents().length == 0);

    auto err = core.value.receive(`{"type":"response","id":"x","seq":0,"error":{"code":"session_not_found","message":"no such session","status":404}}`);
    assert(err.hasValue && !err.value.reply.ok);
    assert(err.value.reply.error.kind == RexErrorKind.api
        && err.value.reply.error.code == "session_not_found" && err.value.reply.error.status == 404);
}
