/**
The client's side of a WebSocket (`docs/specs/websocket/SPEC.md`).

    withHttpClient!((ref client) {
        auto socket = connectWebSocket(client, "wss://example.org/events",
            WebSocketOptions(protocols: ["events.v1"]));
        if (socket.hasError)
            return report(socket.error);
        cast(void) socket.value.sendText(`{"subscribe": "builds"}`);
        for (;;)
        {
            auto message = socket.value.receiveMessage(maximum: 64 * 1024);
            if (message.hasError)
                break; // closed, truncated or failed
            handle(message.value);
        }
    })(sched);
*/
module sparkles.websocket.client;

import core.lifetime : move;

import sparkles.base.memory_source : SourcedArray;
import sparkles.base.random : fillSecureRandom;

import sparkles.http.client : Request, RequestTimes;
import sparkles.http.errors : HttpErrorKind;
import sparkles.http.fields : Fields;

import sparkles.websocket.engine : WsRole;
import sparkles.websocket.handshake : areProtocols, checkAnswer, WsKey;
import sparkles.websocket.socket : Conversation;

public import sparkles.websocket.engine : WsLimits, WsType;
public import sparkles.websocket.errors : WsCode, WsError, WsErrorKind;
public import sparkles.websocket.socket;

/// What to ask a server for.
struct WebSocketOptions
{
    /// The protocols that the program speaks on top, best first.
    const(char[])[] protocols;

    /// WSH2: whether to go on when the server chooses none of them.
    bool protocolOptional;

    /// More fields for the request, such as `Origin` or `Authorization`; or null.
    const(Fields)* fields;

    /// HC40: a path, or null.
    const(char)[] unixSocket;

    /// As for every request of the client.
    RequestTimes times;

    /// Of the conversation.
    WebSocketLimits limits;
}

/**
Connects to `url`, which begins with `ws:` or `wss:`, through `client`, whose filter,
trust and times apply (WSA1).

It fails as `refused` when the server answers with another status than 101, which the
error holds; as `badAnswer` when the answer breaks the rules of the handshake; and as
`noConnection` when there was no answer, for the reason in `cause`.
*/
WebSocketResult!(WebSocket!(WsRole.client, Client)) connectWebSocket(Client)(return ref Client client,
    in char[] url, WebSocketOptions options = WebSocketOptions.init)
{
    alias Socket = WebSocket!(WsRole.client, Client);

    static auto failed(WsErrorKind kind, string rule)
        => webSocketErr!Socket(WebSocketError(WsError(kind, rule: rule)));
    enum noMemory = "no memory for a connection";

    auto address = SourcedArray!char(client.memory);
    bool hasRoom;
    if (const rule = writeHttpUrl(address, url, hasRoom))
        return failed(WsErrorKind.invalidCall, rule);
    if (!hasRoom)
        return failed(WsErrorKind.outOfMemory, noMemory);

    ubyte[16] random;
    if (!fillSecureRandom(random[]))
        return failed(WsErrorKind.noConnection, "the system gave no random bytes");
    const key = WsKey(random);
    auto fields = Fields(client.memory);
    if (options.fields !is null)
        foreach (i; 0 .. options.fields.length)
        {
            const field = (*options.fields)[i];
            if (isOwned(field.name))
                return failed(WsErrorKind.invalidCall, "a field belongs to the handshake");
            if (fields.add(field.name, field.value, field.isSensitive).hasError)
                return failed(WsErrorKind.outOfMemory, noMemory);
        }
    if (fields.add("Sec-WebSocket-Version", "13").hasError || fields.add("Sec-WebSocket-Key", key.text).hasError)
        return failed(WsErrorKind.outOfMemory, noMemory);
    if (options.protocols.length)
    {
        if (!areProtocols(options.protocols))
            return failed(WsErrorKind.invalidCall, "the names of the protocols are tokens, and each occurs once");
        auto list = SourcedArray!char(client.memory);
        foreach (i, name; options.protocols)
            if (i && !list.put(", ") || !list.put(name))
                return failed(WsErrorKind.outOfMemory, noMemory);
        if (fields.add("Sec-WebSocket-Protocol", list[]).hasError)
            return failed(WsErrorKind.outOfMemory, noMemory);
    }

    Request request;
    request.url = address[];
    request.fields = (() @trusted => &fields)(); // until the answer is there
    request.unixSocket = options.unixSocket;
    request.times = options.times;
    auto answer = client.upgrade(request, "websocket");
    if (answer.hasError)
    {
        const isCallers = answer.error.kind == HttpErrorKind.invalidRequest;
        return webSocketErr!Socket(WebSocketError(
            WsError(isCallers ? WsErrorKind.invalidCall : WsErrorKind.noConnection), answer.error));
    }
    if (!answer.value.isAccepted)
        return webSocketErr!Socket(WebSocketError(WsError(WsErrorKind.refused,
            status: cast(ushort) answer.value.response.status, rule: "the server did not change to WebSocket")));
    size_t chosen;
    const wrong = checkAnswer(answer.value.response.fields, key, options.protocols, options.protocolOptional, chosen);
    if (wrong.kind != WsErrorKind.none)
        return webSocketErr!Socket(WebSocketError(wrong));

    auto it = Conversation!(WsRole.client, Client).make(client, options.limits);
    if (it is null)
        return failed(WsErrorKind.outOfMemory, noMemory);
    it.protocol = chosen;
    it.start(answer.value.takeConnection);
    return webSocketOk(Socket(it));
}

// WSH1: `ws` and `wss` stand for `http` and `https`. Returns what is wrong, or null.
private string writeHttpUrl(ref SourcedArray!char to, scope const(char)[] url, out bool hasRoom) @safe pure nothrow @nogc
{
    size_t colon;
    while (colon < url.length && url[colon] != ':')
        ++colon;
    const scheme = url[0 .. colon];
    const isSecure = equals(scheme, "wss");
    if (!isSecure && !equals(scheme, "ws"))
        return "the URL of a WebSocket begins with ws: or wss:";
    foreach (c; url)
        if (c == '#')
            return "the URL of a WebSocket has no fragment";
    hasRoom = to.put(isSecure ? "https" : "http") && to.put(url[colon .. $]);
    return null;
}

// Whether the handshake sets the field.
private bool isOwned(scope const(char)[] name) @safe pure nothrow @nogc
{
    enum prefix = "sec-websocket-";
    return name.length >= prefix.length && equals(name[0 .. prefix.length], prefix);
}

// `lower` has no capital letters.
private bool equals(scope const(char)[] text, string lower) @safe pure nothrow @nogc
{
    if (text.length != lower.length)
        return false;
    foreach (i, c; text)
        if ((c >= 'A' && c <= 'Z' ? cast(char)(c + 32) : c) != lower[i])
            return false;
    return true;
}
