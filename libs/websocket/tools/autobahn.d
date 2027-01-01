#!/usr/bin/env dub
/+ dub.sdl:
    name "autobahn"
    dependency "sparkles:http" path="../../.."
    dependency "sparkles:websocket" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Runs the engine against the Autobahn test suite (section 7 of
`docs/specs/websocket/SPEC.md`), over blocking sockets on loopback.

    wstest -m fuzzingserver -s fuzzingserver.json
    autobahn.d client <port> [folder]

    autobahn.d server <port>
    wstest -m fuzzingclient -s fuzzingclient.json

An echo of every message is what the suite asks for; it judges and writes the
report. With a folder, the client keeps the bytes that it received in each case,
from which `libs/websocket/test/vectors/autobahn.txt` is made.
*/
module autobahn;

import std.conv : text, to;
import std.socket : InternetAddress, Socket, SocketOption, SocketOptionLevel, TcpSocket;
import std.stdio : stderr, writeln;

import sparkles.http;
import sparkles.websocket;

private void random(scope ubyte[] bytes)
{
    import std.stdio : File;

    static File source;
    if (!source.isOpen)
        source = File("/dev/urandom", "rb");
    const got = source.rawRead(bytes);
    assert(got.length == bytes.length);
}

private void sendAll(Socket socket, scope const(ubyte)[] bytes)
{
    while (bytes.length)
    {
        const n = socket.send(bytes);
        if (n <= 0)
            return; // the other side is gone, which receiving will show
        bytes = bytes[n .. $];
    }
}

private void flush(WsRole role)(Socket socket, ref WsEngine!role engine)
{
    while (engine.hasPending)
    {
        static if (role == WsRole.client)
            if (engine.needsRandom)
            {
                ubyte[256] bytes;
                random(bytes[0 .. engine.randomRoom]);
                engine.addRandom(bytes[0 .. engine.randomRoom]);
            }
        foreach (slice; engine.pending[])
        {
            sendAll(socket, slice);
            engine.sent(slice.length);
            break; // `pending` is asked again for the rest
        }
    }
}

/// Echoes until the end, and returns what was received.
private ubyte[] converse(WsRole role)(Socket socket, ubyte[] early, bool keeps, void delegate(string) onText = null)
{
    auto engine = WsEngine!role(WsLimits(misbehaviour: 100_000));
    ubyte[] all = early.dup;
    ubyte[] buffer = new ubyte[](64 * 1024), message;
    auto input = early;
    for (;;)
    {
        const got = engine.receive(input);
        input = input[got.consumed .. $];
        final switch (got.event)
        {
            case WsEvent.needInput:
                flush(socket, engine);
                const n = socket.receive(buffer);
                if (n <= 0)
                {
                    cast(void) engine.transportEnded;
                    continue;
                }
                input = buffer[0 .. n];
                if (keeps)
                    all ~= input;
                break;
            case WsEvent.begin:
                message = null;
                break;
            case WsEvent.data:
                message ~= got.data;
                break;
            case WsEvent.end:
                if (onText)
                    onText(cast(string) message.idup);
                else
                {
                    auto sent = engine.send(engine.type, message);
                    assert(!sent.hasError, sent.error.rule);
                    flush(socket, engine);
                }
                break;
            case WsEvent.ping:
            case WsEvent.pong:
                flush(socket, engine);
                break;
            case WsEvent.closed:
            case WsEvent.truncated:
            case WsEvent.failed:
                flush(socket, engine);
                return all;
        }
    }
}

private ubyte[] open(ushort port, string target, bool keeps, void delegate(string) onText = null)
{
    auto socket = new TcpSocket(new InternetAddress("127.0.0.1", port));
    scope (exit)
        socket.close();
    socket.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, true);
    ubyte[16] bytes;
    random(bytes);
    const key = WsKey(bytes);
    Fields fields;
    cast(void) fields.add("Sec-WebSocket-Key", key.text);
    cast(void) fields.add("Sec-WebSocket-Version", "13");
    Http1Client http;
    const origin = parseUrl(text("http://127.0.0.1:", port)).value.origin;
    assert(!http.request(RequestLine("GET", target, upgrade: "websocket"), origin, BodySize.none, fields).hasError);
    foreach (slice; http.pending[])
        sendAll(socket, slice);
    http.sent(http.pending.bytes);
    ubyte[] input;
    ubyte[4096] buffer;
    for (;;)
    {
        const got = http.receive(input);
        input = input[got.consumed .. $];
        if (got.event == Http1Event.head)
            break;
        assert(got.event == Http1Event.needInput, http.error.rule);
        const n = socket.receive(buffer[]);
        assert(n > 0, "no answer");
        input ~= buffer[0 .. n];
    }
    size_t chosen;
    const wrong = checkAnswer(http.fields, key, null, false, chosen);
    assert(http.status == 101 && wrong.kind == WsErrorKind.none, wrong.rule);
    return converse!(WsRole.client)(socket, input, keeps, onText);
}

private void serve(Socket socket)
{
    scope (exit)
        socket.close();
    socket.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, true);
    Http1Server http;
    ubyte[] input;
    ubyte[4096] buffer;
    for (;;)
    {
        const got = http.receive(input);
        input = input[got.consumed .. $];
        if (got.event == Http1Event.head)
            break;
        if (got.event != Http1Event.needInput)
            return;
        const n = socket.receive(buffer[]);
        if (n <= 0)
            return;
        input ~= buffer[0 .. n];
    }
    const wrong = checkRequest(http.fields);
    if (http.offer is null || wrong.status)
    {
        writeln("refused: ", wrong.rule);
        return;
    }
    WsAcceptText room;
    Fields fields;
    cast(void) fields.add("Sec-WebSocket-Accept", acceptFor(http.fields.get("Sec-WebSocket-Key").value, room));
    assert(!http.acceptOffer(fields).hasError);
    foreach (slice; http.pending[])
        sendAll(socket, slice);
    cast(void) converse!(WsRole.server)(socket, input, false);
}

int main(string[] args)
{
    if (args.length < 3)
    {
        stderr.writeln("usage: autobahn.d (client|server) <port> [folder]");
        return 2;
    }
    const port = args[2].to!ushort;
    if (args[1] == "server")
    {
        import core.thread : Thread;

        auto listener = new TcpSocket;
        listener.setOption(SocketOptionLevel.SOCKET, SocketOption.REUSEADDR, true);
        listener.bind(new InternetAddress("127.0.0.1", port));
        listener.listen(64);
        for (;;)
        {
            auto accepted = listener.accept();
            new Thread({ serve(accepted); }).start();
        }
    }
    uint cases;
    cast(void) open(port, "/getCaseCount", false, (count) { cases = count.to!uint; });
    writeln(cases, " cases");
    foreach (i; 1 .. cases + 1)
    {
        string id;
        cast(void) open(port, text("/getCaseInfo?case=", i), false, (info) { id = info; });
        const keeps = args.length > 3;
        const all = open(port, text("/runCase?case=", i, "&agent=sparkles"), keeps);
        if (keeps)
        {
            import std.array : split;
            import std.file : mkdirRecurse, write;

            mkdirRecurse(args[3]);
            write(text(args[3], "/", id.split('"')[3]), all);
        }
    }
    cast(void) open(port, "/updateReports?agent=sparkles", false);
    return 0;
}
