/**
The Rex terminal data connection and the framing inside its byte stream.

A data connection opens `/api/data` with a one-time ticket from `data.connect`,
performs the binary HELLO/WELCOME handshake, and then carries Ghostty binary
snapshots followed by live VT bytes and Rex APCs. $(LREF RexDataStream) owns
the connection and the resume bookkeeping; $(LREF SnapshotBuffer) finds the
snapshot's FINISH record across chunk boundaries; $(LREF RexApcParser) splits
nonce-matched Rex APCs out of live VT output.
*/
module sparkles.rex.data;

import core.time : msecs;
import std.base64 : Base64Exception, Base64URLNoPadding;
import std.conv : to;

import sparkles.test_runner.attributes : serial;
import sparkles.websocket.client : WsType;
import sparkles.wired : WireName;
import sparkles.wired.json : parseJsonDocument;

import sparkles.rex.endpoint : RexEndpoint;
import sparkles.rex.errors : RexError, RexErrorKind, RexResult, rexFail;
import sparkles.rex.json : decodeWireView, invalidJson, mayBeAbsent, wireString;
import sparkles.rex.loop : RexClient, RexLoop;
import sparkles.rex.socket : closeSocket, openSocket, rexErrorOf, RexSocket, rexTerminalSubprotocol, within;

/// The data endpoint's path.
enum string rexDataPath = "/api/data";
/// The largest binary chunk on a data connection.
enum size_t rexMaxDataChunk = 65536;
/// The snapshot envelope's ten-byte prefix.
private enum ubyte[10] snapshotPrefix = ['G', 'H', 'O', 'S', 'T', 'S', 'N', 'P', 1, 0];
/// The snapshot's FINISH record tag.
private enum ushort snapshotFinishTag = 6;
/// The snapshot size cap (128 MiB).
enum size_t rexSnapshotLimit = 128 * 1024 * 1024;
/// A Rex APC's size cap (1 MiB).
enum size_t rexApcLimit = 1024 * 1024;

/// A data handshake's WELCOME.
struct RexDataWelcome
{
    ubyte[16] token;
    ulong nonce;
    uint retentionMs;
}

/// What `disconnect` remembers for a later RESUME.
struct RexDataResume
{
    ubyte[16] token;
    ulong offset;
    ulong nonce;
}

/// A live terminal data connection. One fiber of its client's loop uses it.
class RexDataStream
{
    private RexClient* client;
    private RexSocket socket;
    ubyte[16] token;
    ulong nonce;
    uint retentionMs;
    ulong received; /// stream bytes delivered to the application after WELCOME

    /// Decodes a `data.connect` ticket (base64url, no padding, 16 bytes).
    static RexResult!(ubyte[16]) decodeTicket(string ticket)
    {
        try
        {
            auto bytes = Base64URLNoPadding.decode(ticket);
            if (bytes.length != 16)
                return rexFail!(ubyte[16])(RexErrorKind.protocol, "a data ticket is not 16 bytes");
            ubyte[16] out_;
            out_[] = bytes[];
            return RexResult!(ubyte[16])(out_);
        }
        catch (Base64Exception e)
            return rexFail!(ubyte[16])(RexErrorKind.protocol, "invalid data ticket: " ~ e.msg);
    }

    /// Opens a fresh data connection with `ticket`.
    static RexResult!RexDataStream connect(ref RexClient client, const ref RexEndpoint endpoint, string ticket,
        string subprotocol = rexTerminalSubprotocol, int timeoutMs = 8000) @system
    {
        auto decoded = decodeTicket(ticket);
        if (decoded.hasError)
            return rexFail!RexDataStream(decoded.error.kind, decoded.error.message);
        ubyte[17] hello;
        hello[0] = 1;
        hello[1 .. 17] = decoded.value[];
        return open(client, endpoint, hello[], subprotocol, timeoutMs, 0, false);
    }

    /// Resumes a dropped connection at `offset` with the last token and nonce.
    static RexResult!RexDataStream resume(ref RexClient client, const ref RexEndpoint endpoint, ubyte[16] token,
        ulong offset, ulong expectedNonce, string subprotocol = rexTerminalSubprotocol,
        int timeoutMs = 8000) @system
    {
        ubyte[25] msg;
        msg[0] = 2;
        msg[1 .. 17] = token[];
        foreach (i; 0 .. 8)
            msg[17 + i] = cast(ubyte)(offset >> (8 * i));
        return open(client, endpoint, msg[], subprotocol, timeoutMs, expectedNonce, true, offset);
    }

    private static RexResult!RexDataStream open(ref RexClient client, const ref RexEndpoint endpoint,
        const(ubyte)[] hello, string subprotocol, int timeoutMs, ulong expectedNonce,
        bool isResume, ulong offset = 0) @system
    {
        auto ds = new RexDataStream;
        ds.client = &client;
        ds.received = offset;
        auto why = RexError(RexErrorKind.timeout, "the data connection timed out");
        const isComplete = within(client, timeoutMs.msecs, {
            why = ds.greet(endpoint, hello, subprotocol);
            if (why == RexError.init && isResume && ds.nonce != expectedNonce)
                why = RexError(RexErrorKind.protocol, "the channel nonce changed on resume");
        });
        if (why == RexError.init && isComplete)
            return RexResult!RexDataStream(ds);
        destroy(ds.socket);
        if (why == RexError.init || why.kind == RexErrorKind.cancelled)
            why = RexError(RexErrorKind.timeout, "the data connection timed out");
        return rexFail!RexDataStream(why.kind, why.message, why.code);
    }

    private RexError greet(const ref RexEndpoint endpoint, const(ubyte)[] hello, string subprotocol) @system
    {
        auto failed = openSocket(*client, endpoint, rexDataPath, subprotocol, socket);
        if (failed != RexError.init)
            return failed;
        auto sent = socket.sendBinary(hello);
        if (sent.hasError)
            return rexErrorOf(sent.error);
        auto message = socket.receiveMessage(maximum: rexMaxDataChunk);
        if (message.hasError)
            return rexErrorOf(message.error);
        if (message.value.type != WsType.binary)
            return RexError(RexErrorKind.protocol, "the data welcome was not binary");
        auto welcome = parseWelcome(message.value.data);
        if (welcome.hasError)
            return welcome.error;
        token = welcome.value.token;
        nonce = welcome.value.nonce;
        retentionMs = welcome.value.retentionMs;
        return RexError.init;
    }

    private static RexResult!RexDataWelcome parseWelcome(const(ubyte)[] bytes)
    {
        if (bytes.length == 2 && bytes[0] == 0x82)
            return rexFail!RexDataWelcome(RexErrorKind.rejected,
                "the data handshake was rejected", "reason 0x" ~ hexByte(bytes[1]));
        if (bytes.length != 32 || bytes[0] != 0x81)
            return rexFail!RexDataWelcome(RexErrorKind.protocol, "malformed data welcome");
        if (bytes[17] != 0 || bytes[18] != 0 || bytes[19] != 0)
            return rexFail!RexDataWelcome(RexErrorKind.protocol, "nonzero reserved data welcome bytes");
        ulong nonce;
        foreach (i; 0 .. 8)
            nonce |= cast(ulong) bytes[24 + i] << (8 * i);
        if (nonce == 0)
            return rexFail!RexDataWelcome(RexErrorKind.protocol, "zero channel nonce");
        uint retention;
        foreach (i; 0 .. 4)
            retention |= cast(uint) bytes[20 + i] << (8 * i);
        RexDataWelcome w;
        w.token[] = bytes[1 .. 17];
        w.nonce = nonce;
        w.retentionMs = retention;
        return RexResult!RexDataWelcome(w);
    }

    private static string hexByte(ubyte b)
    {
        enum chars = "0123456789abcdef";
        char[2] out_ = [chars[b >> 4], chars[b & 0xf]];
        return out_[].idup;
    }

    /// Waits for the next binary chunk and counts its bytes for RESUME. The chunk is
    /// valid until the next call. Only a cancelled fiber gets `cancelled`, and it has
    /// lost nothing.
    RexResult!(const(ubyte)[]) readChunk() @system
    {
        auto message = socket.receiveMessage(maximum: rexMaxDataChunk);
        if (message.hasError)
        {
            const why = rexErrorOf(message.error);
            return rexFail!(const(ubyte)[])(why.kind, why.message);
        }
        if (message.value.type != WsType.binary)
            return rexFail!(const(ubyte)[])(RexErrorKind.protocol, "a data chunk was not binary");
        if (message.value.data.length == 0)
            return rexFail!(const(ubyte)[])(RexErrorKind.protocol, "an empty data chunk");
        received += message.value.data.length;
        return RexResult!(const(ubyte)[])(message.value.data);
    }

    /// Says goodbye, which ends the stream on the server, and drops the connection.
    void close() @system
    {
        closeSocket(*client, socket);
        destroy(socket);
    }

    /// Drops the connection without a goodbye, keeping what a RESUME needs.
    RexDataResume disconnect() @system
    {
        destroy(socket);
        return RexDataResume(token, received, nonce);
    }
}

/// One push into the snapshot framer.
struct SnapshotPush
{
    bool finished;
    ubyte[] snapshot; /// the complete snapshot bytes, including FINISH
    ubyte[] tail;     /// live stream bytes that followed FINISH
}

/// Finds the Ghostty snapshot boundary across arbitrary chunk splits.
class SnapshotBuffer
{
    private ubyte[] bytes;
    private size_t scan;
    private bool complete;

    /// Appends `chunk` and reports when FINISH is complete.
    RexResult!SnapshotPush push(scope const(ubyte)[] chunk)
    {
        if (complete)
            return rexFail!SnapshotPush(RexErrorKind.protocol, "snapshot already complete");
        if (bytes.length + chunk.length > rexSnapshotLimit)
            return rexFail!SnapshotPush(RexErrorKind.tooLarge, "snapshot exceeds 128 MiB");
        bytes ~= chunk;
        if (scan == 0)
        {
            if (bytes.length < snapshotPrefix.length)
                return RexResult!SnapshotPush(SnapshotPush.init);
            if (bytes[0 .. snapshotPrefix.length] != snapshotPrefix[])
                return rexFail!SnapshotPush(RexErrorKind.protocol, "unsupported Ghostty snapshot envelope");
            scan = snapshotPrefix.length;
        }
        while (bytes.length >= scan + 10)
        {
            const tag = cast(ushort)(bytes[scan] | (bytes[scan + 1] << 8));
            const len = cast(ulong) bytes[scan + 2] | (cast(ulong) bytes[scan + 3] << 8)
                | (cast(ulong) bytes[scan + 4] << 16) | (cast(ulong) bytes[scan + 5] << 24);
            if (len > rexSnapshotLimit - scan - 10)
                return rexFail!SnapshotPush(RexErrorKind.tooLarge, "snapshot record exceeds 128 MiB");
            const end = scan + 10 + cast(size_t) len;
            if (end > bytes.length)
                return RexResult!SnapshotPush(SnapshotPush.init);
            scan = end;
            if (tag == snapshotFinishTag)
            {
                SnapshotPush out_;
                out_.finished = true;
                out_.snapshot = bytes[0 .. end].dup;
                out_.tail = bytes[end .. $].dup;
                complete = true;
                bytes = null;
                return RexResult!SnapshotPush(out_);
            }
        }
        return RexResult!SnapshotPush(SnapshotPush.init);
    }
}

/// What one part of a live stream is.
enum RexApcPartKind : ubyte
{
    output,
    metadata,
}

/// A parsed Rex APC's kind.
enum RexApcKind : ubyte
{
    unknown,
    resize,
    theme,
    childExited,
}

/// A `resize` APC.
struct RexResizeApc
{
    @mayBeAbsent
    ushort cols, rows;
    @WireName("cell_width_px") @mayBeAbsent
    int cellWidthPx;
    @WireName("cell_height_px") @mayBeAbsent
    int cellHeightPx;
    @mayBeAbsent
    string owner;
}

/// A color a server sent.
struct RexColor
{
    ubyte red, green, blue;
}

/// Reads `RRGGBB` or `#RRGGBB`.
bool parseRexColor(scope const(char)[] text, out RexColor color) @safe pure nothrow @nogc
{
    if (text.length == 7 && text[0] == '#')
        text = text[1 .. $];
    if (text.length != 6)
        return false;
    uint value;
    foreach (c; text)
    {
        const lower = c | 0x20;
        if (c >= '0' && c <= '9')
            value = value << 4 | (c - '0');
        else if (lower >= 'a' && lower <= 'f')
            value = value << 4 | (lower - 'a' + 10);
        else
            return false;
    }
    color = RexColor(cast(ubyte)(value >> 16), cast(ubyte)(value >> 8), cast(ubyte) value);
    return true;
}

/// Reads one entry of `RexThemeApc.palette`, which is `index=RRGGBB`.
bool parseRexPaletteEntry(scope const(char)[] text, out ubyte index, out RexColor color)
@safe pure nothrow @nogc
{
    uint at;
    foreach (i, c; text)
    {
        if (c == '=')
        {
            index = cast(ubyte) at;
            return i != 0 && parseRexColor(text[i + 1 .. $], color);
        }
        if (c < '0' || c > '9')
            return false;
        at = at * 10 + (c - '0');
        if (at > ubyte.max)
            return false;
    }
    return false;
}

///
@("rex.data.themeColors")
@safe pure nothrow @nogc
unittest
{
    RexColor color;
    ubyte index;
    assert(parseRexColor("1a2B3c", color) && color == RexColor(0x1a, 0x2b, 0x3c));
    assert(parseRexColor("#1a2B3c", color) && color == RexColor(0x1a, 0x2b, 0x3c));
    assert(!parseRexColor("#fff", color) && !parseRexColor("1a2b3g", color) && !parseRexColor("", color));
    assert(parseRexPaletteEntry("255=ff0000", index, color) && index == 255 && color == RexColor(255));
    assert(!parseRexPaletteEntry("256=ff0000", index, color), "the palette has 256 colors");
    assert(!parseRexPaletteEntry("=ff0000", index, color) && !parseRexPaletteEntry("ff0000", index, color));
}

/// A `theme` APC: the terminal's default colors. It replaces the one before it,
/// and a color it leaves out is the built-in one.
struct RexThemeApc
{
    @mayBeAbsent
    string foreground;
    @mayBeAbsent
    string background;
    @mayBeAbsent
    string cursor;
    /// Changes to the 256-color palette. `parseRexPaletteEntry` reads one.
    @mayBeAbsent
    string[] palette;
    @mayBeAbsent
    string scheme; /// `light`, `dark`, or empty to decide from `background`.
}

private struct RexChildExitWire
{
    @WireName("exit_code") @mayBeAbsent
    long exitCode = -1;
}

/// One APC's owned, typed metadata.
struct RexApcMetadata
{
    RexApcKind kind;
    RexResizeApc resize;
    RexThemeApc theme;
    long exitCode = -1;
}

/// A piece emitted by $(LREF RexApcParser).
struct RexApcPart
{
    RexApcPartKind kind;
    const(ubyte)[] output; /// when `kind == output`
    RexApcMetadata metadata; /// when `kind == metadata`
}

/// Parses a `resize` APC metadata record.
RexResizeApc parseResizeApc(const ref RexApcMetadata m) @safe
{
    RexResizeApc r = m.resize;
    return r;
}

/// Parses a `theme` APC metadata record.
const(RexThemeApc) parseThemeApc(const ref RexApcMetadata m) @safe
    => m.theme;

/// An exit code from `child_exited`; -1 when absent.
long parseChildExitApc(const ref RexApcMetadata m) @safe
    => m.exitCode;

/// Splits nonce-matched `ESC _ rex1;<nonce>;<JSON> ESC \` APCs from VT output.
class RexApcParser
{
    private ubyte[] prefix;
    private ubyte[] pending;

    /// Builds the parser for one connection's channel nonce.
    this(ulong nonce)
    {
        prefix = cast(ubyte[]) ("\x1b_rex1;" ~ nonce.to!string ~ ";");
    }

    /// Feeds one chunk and calls `sink` with output and metadata parts in order.
    RexResult!void feed(scope const(ubyte)[] bytes, scope void delegate(RexApcPart) sink)
    {
        if (pending.length)
        {
            ubyte[] joined = pending ~ bytes;
            pending = null;
            return scan(joined, sink);
        }
        return scan(bytes, sink);
    }

    private RexResult!void scan(scope const(ubyte)[] bytes,
        scope void delegate(RexApcPart) sink)
    {
        size_t outFrom;
        size_t i;
        while (i < bytes.length)
        {
            // Find the next ESC.
            size_t at = size_t.max;
            foreach (j; i .. bytes.length)
                if (bytes[j] == 0x1b)
                {
                    at = j;
                    break;
                }
            if (at == size_t.max)
                break;
            const tail = bytes[at .. $];
            if (tail.length < prefix.length)
            {
                // A short tail may still become this channel's prefix.
                bool matches = true;
                foreach (k; 0 .. tail.length)
                    if (tail[k] != prefix[k])
                    {
                        matches = false;
                        break;
                    }
                if (matches)
                {
                    if (outFrom < at)
                        sink(RexApcPart(RexApcPartKind.output, bytes[outFrom .. at]));
                    pending ~= tail;
                    return RexResult!void();
                }
                i = at + 1;
                continue;
            }
            bool matches = true;
            foreach (k; 0 .. prefix.length)
                if (tail[k] != prefix[k])
                {
                    matches = false;
                    break;
                }
            if (!matches)
            {
                i = at + 1;
                continue;
            }
            if (outFrom < at)
                sink(RexApcPart(RexApcPartKind.output, bytes[outFrom .. at]));
            const body = at + prefix.length;
            // Find the ESC \ terminator.
            size_t end = size_t.max;
            foreach (j; body .. bytes.length)
                if (bytes[j] == 0x1b && j + 1 < bytes.length && bytes[j + 1] == '\\')
                {
                    end = j + 2;
                    break;
                }
            if (end == size_t.max)
            {
                if (pending.length + tail.length > rexApcLimit)
                    return rexFail!void(RexErrorKind.tooLarge, "Rex APC exceeds 1 MiB");
                pending ~= tail;
                return RexResult!void();
            }
            if (end - at > rexApcLimit)
                return rexFail!void(RexErrorKind.tooLarge, "Rex APC exceeds 1 MiB");
            const jsonText = cast(const(char)[]) bytes[body .. end - 2];
            auto parsed = parseJsonDocument(jsonText);
            if (parsed.hasError)
                return rexFail!void(RexErrorKind.protocol,
                    "invalid Rex APC JSON: " ~ invalidJson(parsed.error, jsonText));
            auto root = parsed.document.root;
            const type = wireString(root, "type");
            RexApcMetadata meta;
            if (type == "resize")
            {
                auto r = decodeWireView!RexResizeApc(root);
                if (r.hasError)
                    return rexFail!void(r.error.kind, r.error.message);
                meta.kind = RexApcKind.resize;
                meta.resize = r.value;
            }
            else if (type == "theme")
            {
                auto r = decodeWireView!RexThemeApc(root);
                if (r.hasError)
                    return rexFail!void(r.error.kind, r.error.message);
                meta.kind = RexApcKind.theme;
                meta.theme = r.value;
            }
            else if (type == "child_exited")
            {
                auto r = decodeWireView!RexChildExitWire(root);
                if (r.hasError)
                    return rexFail!void(r.error.kind, r.error.message);
                meta.kind = RexApcKind.childExited;
                meta.exitCode = r.value.exitCode;
            }
            else
                meta.kind = RexApcKind.unknown;
            sink(RexApcPart(RexApcPartKind.metadata, null, meta));
            i = end;
            outFrom = end;
        }
        if (outFrom < bytes.length)
            sink(RexApcPart(RexApcPartKind.output, bytes[outFrom .. $]));
        return RexResult!void();
    }
}

// Tests.

@("rex.data.handshakeWelcomeAndReject")
@system unittest
{
    ubyte[32] w;
    w[0] = 0x81;
    w[1 .. 17] = 42;
    w[20 .. 24] = [0x60, 0xea, 0, 0]; // 60000 little-endian
    w[24 .. 32] = [0x15, 0xcd, 0x5b, 0x07, 0, 0, 0, 0]; // 123456789
    auto parsed = RexDataStream.parseWelcome(w[]);
    assert(parsed.hasValue, parsed.error.toString);
    foreach (b; parsed.value.token)
        assert(b == 42);
    assert(parsed.value.retentionMs == 60000);
    assert(parsed.value.nonce == 123456789);
    assert(RexDataStream.parseWelcome(w[0 .. 31]).hasError);
    w[24 .. 32] = 0;
    assert(RexDataStream.parseWelcome(w[]).hasError);
    auto rej = RexDataStream.parseWelcome([0x82, 7]);
    assert(rej.hasError && rej.error.kind == RexErrorKind.rejected && rej.error.code == "reason 0x07");

    // A 16-byte ticket encodes to 22 base64url chars without padding.
    ubyte[16] ticket = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16];
    const text = Base64URLNoPadding.encode(ticket[]).idup;
    assert(text.length == 22);
    auto decoded = RexDataStream.decodeTicket(text);
    assert(decoded.hasValue && decoded.value[] == ticket[]);
    assert(RexDataStream.decodeTicket("bad").hasError);
}

private ubyte[] snapshotRecord(ushort tag, const(ubyte)[] payload)
{
    ubyte[] b;
    b ~= cast(ubyte)(tag & 0xff);
    b ~= cast(ubyte)(tag >> 8);
    b ~= cast(ubyte)(payload.length & 0xff);
    b ~= cast(ubyte)((payload.length >> 8) & 0xff);
    b ~= cast(ubyte)((payload.length >> 16) & 0xff);
    b ~= cast(ubyte)((payload.length >> 24) & 0xff);
    b ~= [0, 0, 0, 0]; // CRC, not checked by the framer
    b ~= payload;
    return b;
}

@("rex.data.snapshotFramesAcrossEverySplit")
@system unittest
{
    ubyte[] bytes = cast(ubyte[]) snapshotPrefix[];
    bytes ~= snapshotRecord(1, cast(const(ubyte)[]) "terminal");
    bytes ~= snapshotRecord(5, null);
    bytes ~= snapshotRecord(4, cast(const(ubyte)[]) "manifest");
    bytes ~= snapshotRecord(3, cast(const(ubyte)[]) "page");
    bytes ~= snapshotRecord(0x4000, cast(const(ubyte)[]) "future");
    bytes ~= snapshotRecord(6, null);
    const snapshotLen = bytes.length;
    bytes ~= cast(const(ubyte)[]) "live";
    foreach (split; 0 .. bytes.length + 1)
    {
        auto p = new SnapshotBuffer;
        SnapshotPush result;
        foreach (part; [bytes[0 .. split], bytes[split .. $]])
        {
            if (result.finished)
            {
                result.tail ~= part;
                continue;
            }
            auto r = p.push(part);
            assert(r.hasValue, r.error.toString);
            result = r.value;
        }
        assert(result.finished, "split " ~ split.to!string);
        assert(result.snapshot.length == snapshotLen);
        assert(cast(const(char)[]) result.tail == "live");
    }
    auto p = new SnapshotBuffer;
    assert(p.push(cast(const(ubyte)[]) "GHOSTSNP\x02\x00").hasError);
    auto big = new SnapshotBuffer;
    assert(big.push(cast(const(ubyte)[]) "GHOSTSNP\x01\x00\x01\x00\xff\xff\xff\xff\x00\x00\x00\x00").hasError);
}

@("rex.data.apcParserSplitsAndMatchesNonce")
@system unittest
{
    auto parser = new RexApcParser(42);
    string outputs;
    RexApcMetadata[] metadata;
    void sink(RexApcPart p)
    {
        if (p.kind == RexApcPartKind.output)
            outputs ~= cast(const(char)[]) p.output;
        else
            metadata ~= p.metadata;
    }
    const stream = "a\x1b_rex1;42;{\"type\":\"resize\",\"cols\":30,\"rows\":4}\x1b\\z";
    assert(!parser.feed(cast(const(ubyte)[]) stream, &sink).hasError);
    assert(outputs == "az", outputs);
    assert(metadata.length == 1 && metadata[0].kind == RexApcKind.resize);
    auto r = parseResizeApc(metadata[0]);
    assert(r.cols == 30 && r.rows == 4);

    // Every split of a stream with a stale nonce and a split terminator.
    const mixed = "pre\x1b_rex1;7;{\"type\":\"stale\"}\x1b\\mid\x1b_rex1;42;{\"type\":\"child_exited\",\"exit_code\":3}\x1b\\post";
    foreach (split; 0 .. mixed.length + 1)
    {
        auto p = new RexApcParser(42);
        string out_;
        RexApcMetadata[] metas;
        void s(RexApcPart part)
        {
            if (part.kind == RexApcPartKind.output)
                out_ ~= cast(const(char)[]) part.output;
            else
                metas ~= part.metadata;
        }
        assert(!p.feed(cast(const(ubyte)[]) mixed[0 .. split], &s).hasError);
        assert(!p.feed(cast(const(ubyte)[]) mixed[split .. $], &s).hasError);
        assert(out_ == "pre\x1b_rex1;7;{\"type\":\"stale\"}\x1b\\midpost", out_);
        assert(metas.length == 1 && metas[0].kind == RexApcKind.childExited);
        assert(parseChildExitApc(metas[0]) == 3);
    }
}

@("rex.data.apcWireFixturesDefaultsAndMalformed")
@system unittest
{
    auto parser = new RexApcParser(7);
    RexApcMetadata[] metadata;
    string output;
    void sink(RexApcPart p)
    {
        if (p.kind == RexApcPartKind.output)
            output ~= cast(const(char)[]) p.output;
        else
            metadata ~= p.metadata;
    }
    const stream = "a\x1b_rex1;7;{\"type\":\"future\",\"x\":1}\x1b\\"
        ~ "b\x1b_rex1;7;{\"type\":\"theme\",\"foreground\":\"#fff\",\"unknown\":true}\x1b\\c";
    assert(!parser.feed(cast(const(ubyte)[]) stream, &sink).hasError);
    assert(output == "abc");
    assert(metadata.length == 2);
    assert(metadata[0].kind == RexApcKind.unknown);
    assert(metadata[1].kind == RexApcKind.theme && metadata[1].theme.foreground == "#fff");
    assert(metadata[1].theme.background is null);

    // A real server writes null for the owner of a terminal that nobody owns.
    metadata = null;
    assert(!new RexApcParser(7).feed(cast(const(ubyte)[])
        "\x1b_rex1;7;{\"type\":\"resize\",\"cols\":80,\"rows\":24,\"owner\":null}\x1b\\", &sink).hasError);
    assert(metadata.length == 1 && metadata[0].resize.cols == 80 && metadata[0].resize.owner is null);

    auto badParser = new RexApcParser(7);
    auto bad = badParser.feed(cast(const(ubyte)[]) "\x1b_rex1;7;{\"type\":\"resize\",\"cols\":\"x\"}\x1b\\", &sink);
    assert(bad.hasError && bad.error.kind == RexErrorKind.protocol);
    auto badJson = new RexApcParser(7).feed(cast(const(ubyte)[]) "\x1b_rex1;7;{\x1b\\", &sink);
    assert(badJson.hasError && badJson.error.kind == RexErrorKind.protocol);
}

@("rex.data.rejectedResumeClosesTransport")
@serial @system unittest
{
    version (linux)
    {
        import core.memory : GC;
        import core.thread : Thread;
        import std.file : dirEntries, SpanMode;
        import std.range : walkLength;
        import sparkles.rex.mock_server : MockRexServer;

        ulong openFds() @system
            => dirEntries("/proc/self/fd", SpanMode.shallow).walkLength;

        cast(void) RexLoop.common; // whose descriptors stay
        const before = openFds();
        auto server = new MockRexServer(false);
        server.resumeAccepted = false;
        scope (exit) server.stop();
        auto ep = RexEndpoint.parse(server.endpoint);
        assert(ep.hasValue);
        ubyte[16] token;
        RexLoop.common.run((ref client) {
            foreach (_; 0 .. 12)
            {
                auto r = RexDataStream.resume(client, ep.value, token, 0, 1, rexTerminalSubprotocol, 1000);
                assert(r.hasError && r.error.kind == RexErrorKind.rejected);
            }
        });
        server.stop();
        Thread.sleep(50.msecs);
        GC.collect();
        const after = openFds();
        assert(after <= before + 2, "rejected RESUME attempts leaked sockets");
    }
}
