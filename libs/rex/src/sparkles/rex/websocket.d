/**
A small RFC 6455 WebSocket client over $(LREF RexStream).

It does what Rex needs: a client handshake with `Sec-WebSocket-Protocol`,
masked client frames, fragmented text/binary messages, automatic pong for
pings, and a close frame with its code and reason. Compression is not
negotiated. The server's first response must accept the requested
subprotocol and carry the matching `Sec-WebSocket-Accept`.
*/
module sparkles.rex.websocket;

import core.time : MonoTime;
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
    private int timeoutMs;
    private ubyte[] pending; // bytes read past the handshake response head
    private size_t maxMessage;
    private bool closeSent;
    private bool closed;
    private enum RecvStage : ubyte { header, extended, mask, payload }
    private RecvStage stage;
    private ubyte[2] hdr;
    private size_t hdrGot;
    private ubyte[8] ext;
    private size_t extGot, extNeed;
    private ubyte[4] mask;
    private size_t maskGot;
    private bool frameFin, frameMasked;
    private ubyte frameOpcode;
    private ulong frameLen;
    private ubyte[] framePayload;
    private size_t payloadGot;
    private ubyte[] fragments;
    private ubyte fragmentOpcode;
    private bool inFragment;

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
        string subprotocol, size_t maxMessage = 1_048_576, const(ubyte)[] keyOverride = null,
        MonoTime deadline = MonoTime.max)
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

        if (!ws.boundWait(deadline))
        {
            stream.close();
            return rexFail!WebSocket(RexErrorKind.timeout, "the WebSocket upgrade timed out");
        }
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
            if (!ws.boundWait(deadline))
            {
                stream.close();
                return rexFail!WebSocket(RexErrorKind.timeout, "the WebSocket upgrade timed out");
            }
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
        stream.abort();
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
        timeoutMs = ms;
        if (stream !is null)
            stream.setTimeout(ms);
    }

    // Never round a positive remainder down to the socket's "wait forever".
    private bool boundWait(MonoTime deadline) @system nothrow
    {
        if (deadline == MonoTime.max)
            return true;
        const now = MonoTime.currTime;
        if (now >= deadline)
            return false;
        const ms = (deadline - now).total!"msecs" + 1;
        const cap = timeoutMs > 0 ? timeoutMs : int.max;
        stream.setTimeout(ms < cap ? cast(int) ms : cap);
        return true;
    }

    /// One absolute budget covers control frames, fragments and short reads.
    /// A timeout leaves the decoder ready to resume at the next byte.
    RexResult!WebSocketMessage recv(MonoTime deadline = MonoTime.max)
    {
        scope (exit) if (deadline != MonoTime.max && timeoutMs > 0) stream.setTimeout(timeoutMs);
        for (;;)
        {
            if (MonoTime.currTime >= deadline)
                return rexFail!WebSocketMessage(RexErrorKind.timeout, "the receive timed out");
            if (stage == RecvStage.header)
            {
                if (hdrGot < hdr.length)
                {
                    auto r = readInto(hdr[], hdrGot, deadline);
                    if (r.hasError)
                        return rexFail!WebSocketMessage(r.error.kind, r.error.message);
                }
                const fin = (hdr[0] & 0x80) != 0;
                const rsv = hdr[0] & 0x70;
                const opcode = hdr[0] & 0x0f;
                const masked = (hdr[1] & 0x80) != 0;
                ulong len = hdr[1] & 0x7f;
                if (rsv != 0)
                {
                    resetFrame();
                    return rexFail!WebSocketMessage(RexErrorKind.protocol, "a reserved WebSocket bit is set");
                }
                frameFin = fin;
                frameMasked = masked;
                frameOpcode = opcode;
                if (len == 126)
                {
                    extNeed = 2;
                    extGot = 0;
                    stage = RecvStage.extended;
                    continue;
                }
                if (len == 127)
                {
                    extNeed = 8;
                    extGot = 0;
                    stage = RecvStage.extended;
                    continue;
                }
                auto fh = finishFrameHeader(len);
                if (fh.hasError)
                {
                    resetFrame();
                    return rexFail!WebSocketMessage(fh.error.kind, fh.error.message);
                }
                continue;
            }
            if (stage == RecvStage.extended)
            {
                if (extGot < extNeed)
                {
                    auto r = readInto(ext[0 .. extNeed], extGot, deadline);
                    if (r.hasError)
                        return rexFail!WebSocketMessage(r.error.kind, r.error.message);
                }
                ulong len;
                if (extNeed == 2)
                    len = (cast(ulong) ext[0] << 8) | ext[1];
                else
                {
                    len = 0;
                    foreach (i; 0 .. 8)
                        len = (len << 8) | ext[i];
                }
                auto fh = finishFrameHeader(len);
                if (fh.hasError)
                {
                    resetFrame();
                    return rexFail!WebSocketMessage(fh.error.kind, fh.error.message);
                }
                continue;
            }
            if (stage == RecvStage.mask)
            {
                if (maskGot < mask.length)
                {
                    auto r = readInto(mask[], maskGot, deadline);
                    if (r.hasError)
                        return rexFail!WebSocketMessage(r.error.kind, r.error.message);
                }
                framePayload = new ubyte[cast(size_t) frameLen];
                payloadGot = 0;
                stage = RecvStage.payload;
                continue;
            }
            if (payloadGot < framePayload.length)
            {
                auto r = readInto(framePayload, payloadGot, deadline);
                if (r.hasError)
                    return rexFail!WebSocketMessage(r.error.kind, r.error.message);
            }
            auto payload = framePayload;
            if (frameMasked)
                foreach (i; 0 .. payload.length)
                    payload[i] ^= mask[i & 3];
            const opcode = frameOpcode;
            const fin = frameFin;
            resetFrame();
            switch (opcode)
            {
                case 0x9: // ping
                {
                    auto rpong = sendFrame(0xa, true, payload);
                    if (rpong.hasError)
                        return rexFail!WebSocketMessage(rpong.error.kind, rpong.error.message);
                    continue;
                }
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
                    resetFragments();
                    return RexResult!WebSocketMessage(WebSocketMessage(WebSocketKind.close,
                        payload, code, reason));
                }
                case 0x0: // continuation
                    if (!inFragment)
                    {
                        resetFragments();
                        return rexFail!WebSocketMessage(RexErrorKind.protocol, "an unexpected continuation frame");
                    }
                    fragments ~= payload;
                    if (fragments.length > maxMessage)
                    {
                        resetFragments();
                        return rexFail!WebSocketMessage(RexErrorKind.tooLarge, "the fragmented message exceeds the connection limit");
                    }
                    if (fin)
                    {
                        const messageOpcode = fragmentOpcode;
                        auto message = fragments;
                        resetFragments();
                        return RexResult!WebSocketMessage(WebSocketMessage(
                            messageOpcode == 0x1 ? WebSocketKind.text : WebSocketKind.binary,
                            message));
                    }
                    break;
                case 0x1: // text
                case 0x2: // binary
                    if (inFragment)
                    {
                        resetFragments();
                        return rexFail!WebSocketMessage(RexErrorKind.protocol, "a new message began inside a fragmented one");
                    }
                    if (fin)
                        return RexResult!WebSocketMessage(WebSocketMessage(
                            opcode == 0x1 ? WebSocketKind.text : WebSocketKind.binary, payload));
                    inFragment = true;
                    fragmentOpcode = opcode;
                    fragments = payload;
                    break;
                default:
                    resetFragments();
                    return rexFail!WebSocketMessage(RexErrorKind.protocol, "an unknown WebSocket opcode");
            }
        }
    }

    private void resetFrame() @safe pure nothrow @nogc
    {
        stage = RecvStage.header;
        hdrGot = 0;
        extGot = 0;
        extNeed = 0;
        maskGot = 0;
        frameFin = false;
        frameMasked = false;
        frameOpcode = 0;
        frameLen = 0;
        framePayload = null;
        payloadGot = 0;
    }

    private void resetFragments() @safe pure nothrow @nogc
    {
        fragments = null;
        fragmentOpcode = 0;
        inFragment = false;
    }

    private RexResult!void finishFrameHeader(ulong len) @system
    {
        if (len > maxMessage)
            return rexFail!void(RexErrorKind.tooLarge, "the WebSocket message exceeds the connection limit");
        if (len > size_t.max)
            return rexFail!void(RexErrorKind.tooLarge, "the WebSocket message is too large");
        const control = frameOpcode >= 0x8;
        if (control && (!frameFin || len > 125))
            return rexFail!void(RexErrorKind.protocol, "a malformed WebSocket control frame");
        frameLen = len;
        if (frameMasked)
            stage = RecvStage.mask;
        else
        {
            framePayload = new ubyte[cast(size_t) len];
            payloadGot = 0;
            stage = RecvStage.payload;
        }
        return RexResult!void();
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

    private RexResult!void readInto(scope ubyte[] buf, ref size_t got, MonoTime deadline) @system
    {
        while (got < buf.length)
        {
            if (pending.length)
            {
                const n = pending.length < buf.length - got ? pending.length : buf.length - got;
                buf[got .. got + n] = pending[0 .. n];
                pending = pending[n .. $];
                got += n;
                continue;
            }
            if (!boundWait(deadline))
                return rexFail!void(RexErrorKind.timeout, "the receive timed out");
            auto r = stream.read(buf[got .. $]);
            if (r.hasError)
                return rexFail!void(r.error.kind, r.error.message);
            if (r.value == 0)
                return rexFail!void(RexErrorKind.closed, "the peer closed the WebSocket");
            got += cast(size_t) r.value;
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

private class TimeoutStream : RexStream
{
    private ubyte[] input;
    private size_t pos;
    private ubyte[] output;
    private bool closed;

    void pushInput(scope const(ubyte)[] bytes)
    {
        input ~= bytes;
    }

    override RexResult!ptrdiff_t read(scope ubyte[] buf) @system
    {
        if (closed)
            return rexFail!ptrdiff_t(RexErrorKind.closed, "stream is closed");
        const avail = input.length - pos;
        if (avail == 0)
            return rexFail!ptrdiff_t(RexErrorKind.timeout, "timeout");
        const n = buf.length < avail ? buf.length : avail;
        buf[0 .. n] = input[pos .. pos + n];
        pos += n;
        return RexResult!ptrdiff_t(cast(ptrdiff_t) n);
    }

    override RexResult!void write(scope const(ubyte)[] data) @system
    {
        if (closed)
            return rexFail!void(RexErrorKind.closed, "stream is closed");
        output ~= data;
        return RexResult!void();
    }

    override void close() nothrow
    {
        closed = true;
    }
}

@("rex.websocket.timeoutsPreserveFrameState")
@system unittest
{
    enum ubyte[16] key = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
    const accept = WebSocket.acceptKey(Base64.encode(key[]).idup);
    const response = "HTTP/1.1 101 Switching Protocols\r\n"
        ~ "Upgrade: websocket\r\nConnection: Upgrade\r\n"
        ~ "Sec-WebSocket-Accept: " ~ accept ~ "\r\n"
        ~ "Sec-WebSocket-Protocol: rex.control.v1\r\n\r\n";
    auto stream = new TimeoutStream;
    stream.pushInput(cast(const(ubyte)[]) response);
    auto ws = WebSocket.connect(stream, "h", "/api/control", rexControlSubprotocol, keyOverride: key[]);
    assert(ws.hasValue, ws.error.toString);
    auto w = ws.value;

    // Mid-header.
    auto frame = serverFrame(0x1, cast(const(ubyte)[]) "hello");
    stream.pushInput(frame[0 .. 1]);
    auto r = w.recv();
    assert(r.hasError && r.error.kind == RexErrorKind.timeout);
    stream.pushInput(frame[1 .. $]);
    auto m = w.recv();
    assert(m.hasValue && cast(const(char)[]) m.value.data == "hello");

    // Mid-payload.
    frame = serverFrame(0x1, cast(const(ubyte)[]) "abcdef");
    stream.pushInput(frame[0 .. 4]);
    r = w.recv();
    assert(r.hasError && r.error.kind == RexErrorKind.timeout);
    stream.pushInput(frame[4 .. $]);
    m = w.recv();
    assert(m.hasValue && cast(const(char)[]) m.value.data == "abcdef");

    // Mid-extended-length header and payload.
    auto big = new ubyte[200];
    big[] = cast(ubyte) 'x';
    frame = serverFrame(0x2, big);
    stream.pushInput(frame[0 .. 3]);
    r = w.recv();
    assert(r.hasError && r.error.kind == RexErrorKind.timeout);
    stream.pushInput(frame[3 .. $]);
    m = w.recv();
    assert(m.hasValue && m.value.kind == WebSocketKind.binary && m.value.data.length == 200);

    // Between continuation frames.
    auto f1 = serverFrame(0x1, cast(const(ubyte)[]) "frag", false);
    auto f2 = serverFrame(0x0, cast(const(ubyte)[]) "ment", true);
    stream.pushInput(f1);
    r = w.recv();
    assert(r.hasError && r.error.kind == RexErrorKind.timeout);
    stream.pushInput(f2);
    m = w.recv();
    assert(m.hasValue && cast(const(char)[]) m.value.data == "fragment");
}
