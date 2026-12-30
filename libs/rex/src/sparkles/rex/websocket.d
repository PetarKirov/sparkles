/**
A small RFC 6455 WebSocket client over $(LREF RexStream).

It does what Rex needs: a client handshake with `Sec-WebSocket-Protocol`,
masked client frames, fragmented text/binary messages, automatic pong for
pings, and a close frame with its code and reason. Compression is not
negotiated. The server's first response must accept the requested
subprotocol and carry the matching `Sec-WebSocket-Accept`.
*/
module sparkles.rex.websocket;

import std.algorithm.searching : canFind, startsWith;
import std.base64 : Base64;
import std.digest.sha : sha1Of;
import std.random : uniform;
import std.string : indexOf, strip, toLower;

import sparkles.rex.errors : RexErrorKind, RexResult, rexFail;
import sparkles.rex.stream : MemoryStream, RexStream;

/// The WebSocket subprotocol of the Rex control connection.
enum string rexControlSubprotocol = "rex.control.v1";
/// The WebSocket subprotocol of a Rex terminal data connection.
enum string rexTerminalSubprotocol = "rex.data.terminal.v1";
/// The magic string RFC 6455 appends to the client key.
private enum string wsGuid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// What a received WebSocket message carries.
enum WebSocketKind : ubyte
{
    text,
    binary,
    close,
}

/// One received WebSocket message.
struct WebSocketMessage
{
    WebSocketKind kind;
    ubyte[] data;      /// payload (text bytes, binary bytes or close payload)
    ushort closeCode;  /// when `kind == close`
    string closeReason;
}

/// A connected WebSocket.
class WebSocket
{
    private RexStream stream;
    private ubyte[] pending; // bytes read past the handshake response head
    private size_t maxMessage;
    private bool closeSent;
    private bool closed;

    /// The `Sec-WebSocket-Accept` value for a client key.
    static string acceptKey(string key) @safe
    {
        auto digest = sha1Of(cast(const(ubyte)[]) (key ~ wsGuid));
        return Base64.encode(digest[]).idup;
    }

    /**
    Performs the client handshake over `stream`, then returns a WebSocket
    bound to it. `keyOverride` is for tests; production generates 16 random
    bytes. The stream is closed when the handshake fails.
    */
    static RexResult!WebSocket connect(RexStream stream, string hostHeader, string path,
        string subprotocol, size_t maxMessage = 1_048_576, const(ubyte)[] keyOverride = null)
    {
        auto ws = new WebSocket;
        ws.stream = stream;
        ws.maxMessage = maxMessage;

        ubyte[16] keyBytes;
        if (keyOverride !is null && keyOverride.length == 16)
            keyBytes[] = keyOverride[];
        else
            foreach (ref b; keyBytes)
                b = cast(ubyte) uniform(0, 256);
        const key = Base64.encode(keyBytes[]).idup;

        string request = "GET " ~ path ~ " HTTP/1.1\r\n"
            ~ "Host: " ~ hostHeader ~ "\r\n"
            ~ "Upgrade: websocket\r\n"
            ~ "Connection: Upgrade\r\n"
            ~ "Sec-WebSocket-Key: " ~ key ~ "\r\n"
            ~ "Sec-WebSocket-Version: 13\r\n";
        if (subprotocol.length)
            request ~= "Sec-WebSocket-Protocol: " ~ subprotocol ~ "\r\n";
        request ~= "\r\n";

        auto wr = stream.writeAll(cast(const(ubyte)[]) request);
        if (wr.hasError)
        {
            stream.close();
            return rexFail!WebSocket(wr.error.kind, wr.error.message);
        }

        ubyte[] head;
        enum size_t maxHead = 64 * 1024;
        size_t headEnd = size_t.max;
        while (headEnd == size_t.max)
        {
            if (head.length >= maxHead)
            {
                stream.close();
                return rexFail!WebSocket(RexErrorKind.protocol, "the WebSocket response head is too large");
            }
            ubyte[1024] chunk = void;
            auto rr = stream.read(chunk[]);
            if (rr.hasError)
            {
                stream.close();
                return rexFail!WebSocket(rr.error.kind, rr.error.message);
            }
            if (rr.value == 0)
            {
                stream.close();
                return rexFail!WebSocket(RexErrorKind.closed, "the server closed before the WebSocket response");
            }
            head ~= chunk[0 .. cast(size_t) rr.value];
            if (head.length >= 4)
                foreach (i; 0 .. head.length - 3)
                    if (head[i] == '\r' && head[i + 1] == '\n' && head[i + 2] == '\r' && head[i + 3] == '\n')
                {
                    headEnd = i + 4;
                    break;
                }
        }
        ws.pending = head[headEnd .. $].dup;
        const response = cast(const(char)[]) head[0 .. headEnd];

        // Status line.
        const firstCrlf = response.indexOf("\r\n");
        if (firstCrlf == -1 || !response.startsWith("HTTP/1.1 101")
            && !response.startsWith("HTTP/1.0 101"))
        {
            stream.close();
            return rexFail!WebSocket(RexErrorKind.protocol, "the server did not answer 101 Switching Protocols");
        }

        string upgrade, connection, accept, protocol, extensions;
        auto rest = response[firstCrlf + 2 .. $];
        while (rest.length)
        {
            const end = rest.indexOf("\r\n");
            const line = end == -1 ? rest : rest[0 .. end];
            rest = end == -1 ? "" : rest[end + 2 .. $];
            if (line.length == 0)
                break;
            const colon = line.indexOf(':');
            if (colon == -1)
                continue;
            const name = line[0 .. colon].strip.toLower.idup;
            const value = line[colon + 1 .. $].strip;
            switch (name)
            {
                case "upgrade": upgrade = value.toLower.idup; break;
                case "connection": connection = value.toLower.idup; break;
                case "sec-websocket-accept": accept = value.idup; break;
                case "sec-websocket-protocol": protocol = value.idup; break;
                case "sec-websocket-extensions": extensions = value.idup; break;
                default: break;
            }
        }

        string why;
        if (upgrade != "websocket")
            why = "the response did not upgrade to websocket";
        else if (!connection.canFind("upgrade"))
            why = "the response did not name Connection: Upgrade";
        else if (accept != acceptKey(key))
            why = "the response's Sec-WebSocket-Accept does not match";
        else if (subprotocol.length && protocol != subprotocol)
            why = "the server did not negotiate " ~ subprotocol;
        else if (extensions.length)
            why = "the server selected an extension that was not requested";
        if (why.length)
        {
            stream.close();
            return rexFail!WebSocket(RexErrorKind.protocol, why);
        }
        return RexResult!WebSocket(ws);
    }

    /// Sends a text message.
    RexResult!void sendText(string text)
    {
        if (text.length > maxMessage)
            return rexFail!void(RexErrorKind.tooLarge, "the text message exceeds the connection limit");
        return sendFrame(0x1, true, cast(const(ubyte)[]) text);
    }

    /// Sends a binary message.
    RexResult!void sendBinary(scope const(ubyte)[] data)
    {
        if (data.length > maxMessage)
            return rexFail!void(RexErrorKind.tooLarge, "the binary message exceeds the connection limit");
        return sendFrame(0x2, true, data);
    }

    /// Sends a ping.
    RexResult!void sendPing(scope const(ubyte)[] data = null)
    {
        if (data.length > 125)
            return rexFail!void(RexErrorKind.protocol, "a ping payload is at most 125 bytes");
        return sendFrame(0x9, true, data);
    }

    /// Sends a close frame (once); `close` also closes the transport.
    RexResult!void sendClose(ushort code = 1000, string reason = "")
    {
        if (closeSent || closed)
            return RexResult!void();
        ubyte[] payload = new ubyte[2 + reason.length];
        payload[0] = cast(ubyte)(code >> 8);
        payload[1] = cast(ubyte) code;
        payload[2 .. $] = cast(const(ubyte)[]) reason;
        closeSent = true;
        return sendFrame(0x8, true, payload);
    }

    /// Sends a close frame if needed and closes the stream.
    void close() nothrow
    {
        if (closed)
            return;
        if (!closeSent)
        {
            try
                cast(void) sendClose();
            catch (Throwable)
            {
            }
        }
        closed = true;
        stream.close();
    }

    /// Drops the transport without a close frame (a network loss to the server).
    void abort() nothrow
    {
        if (closed)
            return;
        closed = true;
        closeSent = true;
        stream.close();
    }

    /// Whether the connection has been closed locally.
    bool isClosed() const
        => closed;

    /// Changes the largest message accepted after the handshake (from WELCOME's
    /// `max_message_bytes`).
    void setMaxMessage(size_t limit)
    {
        if (limit > 0)
            maxMessage = limit;
    }

    /// Changes the underlying transport's blocking timeout.
    void setTimeout(int ms) nothrow
    {
        if (stream !is null)
            stream.setTimeout(ms);
    }

    /**
    Reads the next application message. Ping is answered with pong and pong
    is ignored; a close frame is returned as `WebSocketKind.close`.
    */
    RexResult!WebSocketMessage recv()
    {
        ubyte[] fragments;
        ubyte fragmentOpcode;
        bool inFragment;

        for (;;)
        {
            ubyte[2] hdr = void;
            auto hr = readExact(hdr[]);
            if (hr.hasError)
                return rexFail!WebSocketMessage(hr.error.kind, hr.error.message);
            const fin = (hdr[0] & 0x80) != 0;
            const rsv = hdr[0] & 0x70;
            const opcode = hdr[0] & 0x0f;
            const masked = (hdr[1] & 0x80) != 0;
            ulong len = hdr[1] & 0x7f;
            if (rsv != 0)
                return rexFail!WebSocketMessage(RexErrorKind.protocol, "a reserved WebSocket bit is set");
            if (len == 126)
            {
                ubyte[2] b = void;
                auto rr2 = readExact(b[]);
                if (rr2.hasError)
                    return rexFail!WebSocketMessage(rr2.error.kind, rr2.error.message);
                len = (cast(ulong) b[0] << 8) | b[1];
            }
            else if (len == 127)
            {
                ubyte[8] b = void;
                auto rr8 = readExact(b[]);
                if (rr8.hasError)
                    return rexFail!WebSocketMessage(rr8.error.kind, rr8.error.message);
                len = 0;
                foreach (i; 0 .. 8)
                    len = (len << 8) | b[i];
            }
            const control = opcode >= 0x8;
            if (control && (!fin || len > 125))
                return rexFail!WebSocketMessage(RexErrorKind.protocol, "a malformed WebSocket control frame");
            if (len > maxMessage)
                return rexFail!WebSocketMessage(RexErrorKind.tooLarge, "the WebSocket message exceeds the connection limit");
            if (len > size_t.max)
                return rexFail!WebSocketMessage(RexErrorKind.tooLarge, "the WebSocket message is too large");

            ubyte[4] maskKey = void;
            if (masked)
            {
                auto rmk = readExact(maskKey[]);
                if (rmk.hasError)
                    return rexFail!WebSocketMessage(rmk.error.kind, rmk.error.message);
            }
            ubyte[] payload = new ubyte[cast(size_t) len];
            if (len)
            {
                auto rp = readExact(payload);
                if (rp.hasError)
                    return rexFail!WebSocketMessage(rp.error.kind, rp.error.message);
            }
            if (masked)
                foreach (i; 0 .. payload.length)
                    payload[i] ^= maskKey[i & 3];

            switch (opcode)
            {
                case 0x9: // ping
                    {
                        auto rpong = sendFrame(0xa, true, payload);
                        if (rpong.hasError)
                            return rexFail!WebSocketMessage(rpong.error.kind, rpong.error.message);
                    }
                    continue;
                case 0xa: // pong
                    continue;
                case 0x8: // close
                {
                    ushort code = 1000;
                    string reason;
                    if (payload.length >= 2)
                    {
                        code = cast(ushort)((payload[0] << 8) | payload[1]);
                        reason = (cast(const(char)[]) payload[2 .. $]).idup;
                    }
                    if (!closeSent)
                    {
                        closeSent = true;
                        cast(void) sendFrame(0x8, true, payload);
                    }
                    return RexResult!WebSocketMessage(WebSocketMessage(WebSocketKind.close,
                        payload, code, reason));
                }
                case 0x0: // continuation
                    if (!inFragment)
                        return rexFail!WebSocketMessage(RexErrorKind.protocol, "an unexpected continuation frame");
                    fragments ~= payload;
                    if (fragments.length > maxMessage)
                        return rexFail!WebSocketMessage(RexErrorKind.tooLarge, "the fragmented message exceeds the connection limit");
                    if (fin)
                    {
                        inFragment = false;
                        return RexResult!WebSocketMessage(WebSocketMessage(
                            fragmentOpcode == 0x1 ? WebSocketKind.text : WebSocketKind.binary,
                            fragments));
                    }
                    break;
                case 0x1: // text
                case 0x2: // binary
                    if (inFragment)
                        return rexFail!WebSocketMessage(RexErrorKind.protocol, "a new message began inside a fragmented one");
                    if (fin)
                        return RexResult!WebSocketMessage(WebSocketMessage(
                            opcode == 0x1 ? WebSocketKind.text : WebSocketKind.binary, payload));
                    inFragment = true;
                    fragmentOpcode = opcode;
                    fragments = payload;
                    break;
                default:
                    return rexFail!WebSocketMessage(RexErrorKind.protocol, "an unknown WebSocket opcode");
            }
        }
    }

    private RexResult!void sendFrame(ubyte opcode, bool fin, scope const(ubyte)[] payload)
    {
        if (closed)
            return rexFail!void(RexErrorKind.closed, "the WebSocket is closed");
        ubyte[] frame;
        frame ~= cast(ubyte)((fin ? 0x80 : 0) | opcode);
        const len = payload.length;
        if (len <= 125)
            frame ~= cast(ubyte)(0x80 | len);
        else if (len <= 65535)
        {
            frame ~= cast(ubyte)(0x80 | 126);
            frame ~= cast(ubyte)(len >> 8);
            frame ~= cast(ubyte) len;
        }
        else
        {
            frame ~= cast(ubyte)(0x80 | 127);
            foreach (shift; [56, 48, 40, 32, 24, 16, 8, 0])
                frame ~= cast(ubyte)(len >> shift);
        }
        ubyte[4] mask;
        foreach (ref b; mask)
            b = cast(ubyte) uniform(0, 256);
        frame ~= mask[];
        foreach (i, b; payload)
            frame ~= cast(ubyte)(b ^ mask[i & 3]);
        return stream.writeAll(frame);
    }

    private RexResult!void readExact(scope ubyte[] buf)
    {
        size_t done;
        while (done < buf.length)
        {
            if (pending.length)
            {
                const n = pending.length < buf.length - done ? pending.length : buf.length - done;
                buf[done .. done + n] = pending[0 .. n];
                pending = pending[n .. $];
                done += n;
                continue;
            }
            auto r = stream.read(buf[done .. $]);
            if (r.hasError)
                return rexFail!void(r.error.kind, r.error.message);
            if (r.value == 0)
                return rexFail!void(RexErrorKind.closed, "the peer closed the WebSocket");
            done += r.value;
        }
        return RexResult!void();
    }
}

// Tests.

private ubyte[] serverFrame(ubyte opcode, const(ubyte)[] payload, bool fin = true)
{
    ubyte[] f;
    f ~= cast(ubyte)((fin ? 0x80 : 0) | opcode);
    if (payload.length <= 125)
        f ~= cast(ubyte) payload.length;
    else if (payload.length <= 65535)
    {
        f ~= 126;
        f ~= cast(ubyte)(payload.length >> 8);
        f ~= cast(ubyte) payload.length;
    }
    else
    {
        f ~= 127;
        foreach (shift; [56, 48, 40, 32, 24, 16, 8, 0])
            f ~= cast(ubyte)(payload.length >> shift);
    }
    f ~= payload;
    return f;
}

private ubyte[] maskedClientFrame(ubyte opcode, const(ubyte)[] payload, bool fin = true)
{
    // Tests decode client frames with the mask written by `sendFrame`; the
    // mask is random, so parse it back from the frame.
    ubyte[] f;
    f ~= cast(ubyte)((fin ? 0x80 : 0) | opcode);
    if (payload.length <= 125)
        f ~= cast(ubyte)(0x80 | payload.length);
    else
    {
        f ~= cast(ubyte)(0x80 | 126);
        f ~= cast(ubyte)(payload.length >> 8);
        f ~= cast(ubyte) payload.length;
    }
    ubyte[4] mask = [1, 2, 3, 4];
    f ~= mask[];
    foreach (i, b; payload)
        f ~= cast(ubyte)(b ^ mask[i & 3]);
    return f;
}

@("rex.websocket.handshakeAndFrames")
@system unittest
{
    enum ubyte[16] key = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
    const accept = WebSocket.acceptKey(Base64.encode(key[]).idup);
    const response = "HTTP/1.1 101 Switching Protocols\r\n"
        ~ "Upgrade: websocket\r\nConnection: Upgrade\r\n"
        ~ "Sec-WebSocket-Accept: " ~ accept ~ "\r\n"
        ~ "Sec-WebSocket-Protocol: rex.control.v1\r\n\r\n";
    auto stream = new MemoryStream;
    stream.pushInput(cast(const(ubyte)[]) response);
    auto ws = WebSocket.connect(stream, "example.com:7297", "/api/control",
        rexControlSubprotocol, keyOverride: key[]);
    assert(ws.hasValue, ws.error.toString);

    // The request names the path, host, upgrade and subprotocol.
    const request = cast(const(char)[]) stream.written;
    assert(request.indexOf("GET /api/control HTTP/1.1\r\n") != -1);
    assert(request.indexOf("Host: example.com:7297\r\n") != -1);
    assert(request.indexOf("Sec-WebSocket-Protocol: rex.control.v1\r\n") != -1);

    // A text message comes back.
    stream.pushInput(serverFrame(0x1, cast(const(ubyte)[]) "hello"));
    auto msg = ws.value.recv();
    assert(msg.hasValue && msg.value.kind == WebSocketKind.text);
    assert(cast(const(char)[]) msg.value.data == "hello");

    // Ping is answered with pong and skipped.
    stream.pushInput(serverFrame(0x9, cast(const(ubyte)[]) "p"));
    stream.pushInput(serverFrame(0x1, cast(const(ubyte)[]) "after"));
    auto msg2 = ws.value.recv();
    assert(msg2.hasValue && cast(const(char)[]) msg2.value.data == "after");
    assert(stream.written.length > request.length);

    // Fragmentation and a close frame.
    stream.pushInput(serverFrame(0x1, cast(const(ubyte)[]) "frag", false));
    stream.pushInput(serverFrame(0x0, cast(const(ubyte)[]) "ment", true));
    auto msg3 = ws.value.recv();
    assert(msg3.hasValue && cast(const(char)[]) msg3.value.data == "fragment");
    ubyte[] closePayload = [0x03, 0xed];
    stream.pushInput(serverFrame(0x8, closePayload));
    auto msg4 = ws.value.recv();
    assert(msg4.hasValue && msg4.value.kind == WebSocketKind.close && msg4.value.closeCode == 1005);

    // A bad accept is refused.
    auto badStream = new MemoryStream;
    badStream.pushInput(cast(const(ubyte)[]) "HTTP/1.1 101 OK\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: nope\r\nSec-WebSocket-Protocol: rex.control.v1\r\n\r\n");
    auto bad = WebSocket.connect(badStream, "h", "/api/control", rexControlSubprotocol, keyOverride: key[]);
    assert(bad.hasError && bad.error.kind == RexErrorKind.protocol);
}

@("rex.websocket.clientMasksAndEncodesLengths")
@system unittest
{
    auto stream = new MemoryStream;
    // Use a key whose base64 is known; the handshake is only a vehicle here.
    enum ubyte[16] key = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
    const a = WebSocket.acceptKey(Base64.encode(key[]).idup);
    stream.pushInput(cast(const(ubyte)[]) ("HTTP/1.1 101 OK\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " ~ a ~ "\r\nSec-WebSocket-Protocol: rex.control.v1\r\n\r\n"));
    auto ws = WebSocket.connect(stream, "h", "/api/control", rexControlSubprotocol, keyOverride: key[]);
    assert(ws.hasValue, ws.error.toString);
    stream.takeWritten();
    assert(!ws.value.sendText("hello").hasError);
    auto f = stream.takeWritten();
    assert(f[0] == 0x81);
    assert((f[1] & 0x80) != 0); // client frames are masked
    assert((f[1] & 0x7f) == 5);
    ubyte[4] mask = f[2 .. 6];
    foreach (i; 0 .. 5)
        assert((f[6 + i] ^ mask[i & 3]) == cast(ubyte) "hello"[i]);

    // A 200-byte payload uses the 16-bit length form.
    auto big = new char[200];
    big[] = 'x';
    assert(!ws.value.sendText(cast(string) big).hasError);
    auto g = stream.takeWritten();
    assert(g[0] == 0x81 && g[1] == (0x80 | 126));
    assert(((cast(ushort) g[2] << 8) | g[3]) == 200);
}
