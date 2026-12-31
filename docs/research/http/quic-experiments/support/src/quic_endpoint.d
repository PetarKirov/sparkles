/**
 * The smallest QUIC version 1 endpoint that can complete a handshake, carry one
 * stream and send 0-RTT, over datagrams in memory.
 *
 * It exists to show that the secrets of `quic_tls` protect packets another
 * endpoint accepts. It is not an engine: a datagram is assumed to arrive, once
 * and in order, so there is no loss detection, no retransmission, no congestion
 * or flow control, no timer and no closing state. `docs/research/http/quic.md`
 * lists what those take.
 *
 * Shared by the programs in `docs/research/http/quic-experiments/`.
 */
module quic_endpoint;

import openssl_shim : qx_early_accepted, SSL_CTX, SSL_SESSION;
import packet_protection;
import quic_tls;

@nogc nothrow:

enum size_t datagramSize = 1200, idLength = 8;
private immutable ubyte[4] versionOne = [0, 0, 0, 1];

/// Packet number spaces: 0-RTT and 1-RTT share the last one.
enum Space : ubyte
{
    initial,
    handshake,
    application,
}

private Space spaceOf(Level l) @safe pure
    => l == Level.initial ? Space.initial : l == Level.handshake ? Space.handshake : Space.application;

/// Writes QUIC's variable-length integers and octets into a caller's buffer.
struct Cursor
{
@nogc nothrow @safe pure:
    ubyte[] buffer;
    size_t at;

    void octet(ubyte b) scope { buffer[at++] = b; }

    void octets(scope const(ubyte)[] b) scope
    {
        buffer[at .. at + b.length] = b[];
        at += b.length;
    }

    void varint(ulong v) scope
    {
        const log = v < 1 << 6 ? 0 : v < 1 << 14 ? 1 : v < 1 << 30 ? 2 : 3, n = size_t(1) << log;
        foreach (i; 0 .. n)
            buffer[at + i] = cast(ubyte)(v >> (8 * (n - 1 - i)));
        buffer[at] |= log << 6;
        at += n;
    }

    /// A transport parameter whose value is an integer below 2^30.
    void parameter(uint id, uint value) scope
    {
        varint(id);
        octet(4);
        foreach (i; 0 .. 4)
            octet(cast(ubyte)((value >> (24 - 8 * i)) | (i == 0 ? 0x80 : 0)));
    }

    void parameter(uint id, scope const(ubyte)[] value) scope
    {
        varint(id);
        varint(value.length);
        octets(value);
    }
}

/// Reads the same; `bad` is sticky and every read after it returns zero.
struct Reader
{
@nogc nothrow @safe pure:
    const(ubyte)[] left;
    bool bad;

    const(ubyte)[] octets(ulong n) return
    {
        if (bad || n > left.length)
        {
            bad = true;
            return null;
        }
        auto r = left[0 .. cast(size_t) n];
        left = left[cast(size_t) n .. $];
        return r;
    }

    ubyte octet()
    {
        auto o = octets(1);
        return bad ? 0 : o[0];
    }

    ulong varint()
    {
        const first = octet();
        ulong v = first & 0x3f;
        foreach (_; 1 .. 1 << (first >> 6))
            v = v << 8 | octet();
        return bad ? 0 : v;
    }
}

/// Counts of what one endpoint put on the wire or took from it.
struct Traffic
{
    size_t datagrams, octets, packets;
}

/// One end of a connection. Do not move it once opened.
struct Endpoint
{
@nogc nothrow:
    Tls tls;
    Traffic sent, received;
    bool failed;
    bool confirmed;             /// HANDSHAKE_DONE sent (server) or received (client)
    ulong closeCode = ulong.max; /// the code of a CONNECTION_CLOSE received

    /// Application octets to send on stream 0 with FIN; borrowed until sent.
    const(ubyte)[] payload;
    bool payloadSent, payloadInEarly;
    ubyte[256] arrived;         /// stream 0, from the peer
    size_t arrivedLength;
    size_t arrivedEarly;        /// how much of it came in 0-RTT packets
    bool arrivedAll;
    size_t undecryptable;       /// packets without keys, or refused

    private PacketKeys[4] readKeys, writeKeys; // by Level
    private ubyte[20] peerId;
    private ubyte peerIdLength;
    private ubyte[idLength] localId;
    private bool peerIdKnown;
    private ulong[3] nextNumber, firstSeen, lastSeen;
    private bool[3] seen, acknowledge;
    private ulong[4] cryptoOffset;

    @disable this(this);

    /// The limits both sides announce, in the form of transport parameters.
    private static void limits(ref Cursor c)
    {
        c.parameter(0x01, 30_000);  // max_idle_timeout, ms
        c.parameter(0x03, 1472);    // max_udp_payload_size
        c.parameter(0x04, 1 << 20); // initial_max_data
        c.parameter(0x05, 1 << 18); // initial_max_stream_data_bidi_local
        c.parameter(0x06, 1 << 18); // initial_max_stream_data_bidi_remote
        c.parameter(0x07, 1 << 18); // initial_max_stream_data_uni
        c.parameter(0x08, 100);     // initial_max_streams_bidi
        c.parameter(0x09, 3);       // initial_max_streams_uni
    }

    /// Starts a client; the first datagrams are ready in `poll` afterwards.
    bool connect(SSL_CTX* ctx, const(char)* host, SSL_SESSION* session = null, bool early = false)
    {
        // Fixed identifiers keep the program deterministic. A real endpoint
        // draws them, at least 8 octets for the first destination (RFC 9000, 7.2).
        static immutable ubyte[8] first = [0xd1, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8];
        localId = [0xc1, 1, 2, 3, 4, 5, 6, 7];
        peerId[0 .. 8] = first[];
        peerIdLength = 8;
        ubyte[128] space;
        auto c = Cursor(space[]);
        limits(c);
        const n = c.at;
        c.parameter(0x0f, localId[]); // initial_source_connection_id
        if (!tls.open(ctx, false, space[0 .. c.at], n, host, session, early) || !installInitial(peerId[0 .. 8]))
            return false;
        return run();
    }

    /// Creates a server for a client that chose `firstId` as destination.
    bool accept(SSL_CTX* ctx, scope const(ubyte)[] firstId, bool early = false)
    {
        localId = [0x51, 1, 2, 3, 4, 5, 6, 7];
        ubyte[128] space;
        auto c = Cursor(space[]);
        limits(c);
        const n = c.at;
        c.parameter(0x00, firstId); // original_destination_connection_id
        c.parameter(0x0f, localId[]);
        return tls.open(ctx, true, space[0 .. c.at], n, null, null, early) && installInitial(firstId);
    }

    void close()
    {
        tls.close();
        foreach (l; 0 .. 4)
        {
            readKeys[l].release();
            writeKeys[l].release();
        }
    }

    private bool installInitial(scope const(ubyte)[] firstId)
    {
        ubyte[32] client, server;
        return initialSecrets(firstId, client, server)
            && writeKeys[Level.initial].install(Suite.aes128, tls.server ? server[] : client[], true)
            && readKeys[Level.initial].install(Suite.aes128, tls.server ? client[] : server[], false);
    }

    /// Runs TLS and turns new secrets into packet keys.
    private bool run()
    {
        const p = tls.advance();
        foreach (l; levels[1 .. $])
        {
            if (tls.writeSecrets[l].order && !writeKeys[l].ready
                && !writeKeys[l].install(tls.writeSecrets[l].suite, tls.writeSecrets[l].value, true))
                return false;
            if (tls.readSecrets[l].order && !readKeys[l].ready
                && !readKeys[l].install(tls.readSecrets[l].suite, tls.readSecrets[l].value, false))
                return false;
        }
        // The server refused 0-RTT, so what was sent in it never happened: the
        // stream starts again in 1-RTT.
        if (p == Progress.complete && payloadInEarly && !qx_early_accepted(tls.ssl))
            payloadSent = payloadInEarly = false;
        return p != Progress.failed;
    }

    // ── sending ─────────────────────────────────────────────────────────────

    /// Writes the next datagram into `room`; empty when there is nothing to send.
    ubyte[] poll(return scope ubyte[] room)
    {
        assert(room.length >= datagramSize);
        size_t at;
        // Both ends pad a datagram that carries an ack-eliciting Initial (RFC 9000,
        // 14.1), with PADDING frames in its last packet.
        const pad = wants(Level.initial);
        auto last = Level.initial;
        foreach (l; levels)
            if (wants(l))
                last = l;
        foreach (l; levels)
            if (wants(l) && datagramSize - at >= 64)
                at += addPacket(l, room[at .. datagramSize], pad && l == last);
        if (at == 0)
            return null;
        ++sent.datagrams;
        sent.octets += at;
        return room[0 .. at];
    }

    private enum Level[4] levels = [Level.initial, Level.early, Level.handshake, Level.application];

    // 0-RTT stops once 1-RTT keys exist; 1-RTT carries the stream from there on.
    private bool wantsStream(Level l) const
        => payload.length > 0 && !payloadSent && (l == Level.early
            ? !writeKeys[Level.application].ready : l == Level.application && tls.complete);

    private bool wantsDone(Level l) const
        => l == Level.application && tls.server && tls.complete && !confirmed;

    private bool wants(Level l) const
        => writeKeys[l].ready && (tls.output[l].sent < tls.output[l].filled || wantsStream(l) || wantsDone(l)
            || (l != Level.early && acknowledge[spaceOf(l)]));

    private size_t addPacket(Level l, ubyte[] room, bool pad)
    {
        const space = spaceOf(l);
        auto crypto = &tls.output[l];
        const isEarly = l == Level.early, stream = wantsStream(l), done = wantsDone(l);
        const ack = acknowledge[space] && !isEarly;

        auto c = Cursor(room);
        size_t lengthAt;
        if (l == Level.application)
        {
            c.octet(0x43); // short header, four-octet packet number
            c.octets(peerId[0 .. peerIdLength]);
        }
        else
        {
            c.octet(0xc3 | (l == Level.initial ? 0 : isEarly ? 0x10 : 0x20));
            c.octets(versionOne[]);
            c.octet(peerIdLength);
            c.octets(peerId[0 .. peerIdLength]);
            c.octet(idLength);
            c.octets(localId[]);
            if (l == Level.initial)
                c.varint(0); // no token
            lengthAt = c.at;
            c.at += 2;
        }
        const pnAt = c.at, pn = nextNumber[space]++;
        foreach (i; 0 .. 4)
            c.octet(cast(ubyte)(pn >> (24 - 8 * i)));
        const header = c.at;

        if (ack)
        {
            c.octet(0x02);
            c.varint(lastSeen[space]);
            c.varint(0); // delay
            c.varint(0); // no further ranges
            c.varint(lastSeen[space] - firstSeen[space]);
            acknowledge[space] = false;
        }
        if (done)
        {
            c.octet(0x1e);
            confirmed = true;
        }
        if (stream)
        {
            c.octet(0x0b); // STREAM with LEN and FIN, at offset 0
            c.varint(0);
            c.varint(payload.length);
            c.octets(payload);
            payloadSent = true;
            payloadInEarly = isEarly;
        }
        if (crypto.sent < crypto.filled)
        {
            const room2 = room.length - c.at - tagLength - 16, pending = crypto.filled - crypto.sent;
            const n = pending < room2 ? pending : room2;
            c.octet(0x06);
            c.varint(crypto.sent);
            c.varint(n);
            c.octets(crypto.octets[crypto.sent .. crypto.sent + n]);
            crypto.sent += n;
        }
        while (c.at - pnAt < 4) // enough for the header protection sample
            c.octet(0);
        if (pad)
            while (c.at < room.length - tagLength)
                c.octet(0);
        const total = c.at + tagLength;
        if (l != Level.application)
        {
            const length = total - pnAt;
            room[lengthAt] = cast(ubyte)(0x40 | length >> 8);
            room[lengthAt + 1] = cast(ubyte) length;
        }
        ++sent.packets;
        if (!writeKeys[l].seal(room[0 .. total], header, pn) || !writeKeys[l].protect(room[0 .. total], pnAt))
            failed = true;
        return total;
    }

    // ── receiving ───────────────────────────────────────────────────────────

    /// Takes one datagram; its packets are opened in place.
    void receive(ubyte[] datagram)
    {
        ++received.datagrams;
        received.octets += datagram.length;
        while (datagram.length > 0 && !failed)
        {
            size_t pnAt = 1 + idLength, end = datagram.length;
            auto level = Level.application;
            if (datagram[0] & 0x80)
            {
                auto r = Reader(datagram[1 .. $]);
                auto versionOctets = r.octets(4);
                cast(void) r.octets(r.octet());
                auto source = r.octets(r.octet());
                if (r.bad || source.length > peerId.length || versionOctets != versionOne[])
                    return;
                const type = datagram[0] >> 4 & 3;
                if (type == 3)
                    return; // Retry: not in this endpoint
                level = type == 0 ? Level.initial : type == 1 ? Level.early : Level.handshake;
                if (!peerIdKnown)
                {
                    peerId[0 .. source.length] = source[];
                    peerIdLength = cast(ubyte) source.length;
                    peerIdKnown = true;
                }
                if (level == Level.initial)
                    cast(void) r.octets(r.varint()); // token
                const length = r.varint();
                pnAt = datagram.length - r.left.length;
                if (r.bad || length > r.left.length)
                    return;
                end = pnAt + cast(size_t) length;
            }
            else if (!(datagram[0] & 0x40) || datagram.length < pnAt)
                return;
            open(level, datagram[0 .. end], pnAt);
            datagram = datagram[end .. $];
        }
    }

    private void open(Level level, ubyte[] packet, size_t pnAt)
    {
        auto keys = &readKeys[level];
        const space = spaceOf(level);
        const pnLength = keys.ready ? keys.unprotect(packet, pnAt) : 0;
        if (pnLength == 0)
        {
            ++undecryptable;
            return;
        }
        ulong truncated;
        foreach (b; packet[pnAt .. pnAt + pnLength])
            truncated = truncated << 8 | b;
        const pn = decodePacketNumber(seen[space] ? lastSeen[space] + 1 : 0, truncated, pnLength);
        if (!keys.open(packet, pnAt + pnLength, pn))
        {
            ++undecryptable;
            return;
        }
        ++received.packets;
        if (!seen[space] || pn != lastSeen[space] + 1)
            firstSeen[space] = pn; // acknowledge the latest run only
        lastSeen[space] = pn;
        seen[space] = true;
        if (!frames(level, packet[pnAt + pnLength .. $ - tagLength], acknowledge[space]))
            failed = true;
    }

    private bool frames(Level level, scope const(ubyte)[] content, ref bool ackEliciting)
    {
        auto r = Reader(content);
        while (r.left.length > 0 && !r.bad)
        {
            const type = r.varint();
            if (type != 0 && type != 2 && type != 3 && type != 0x1c && type != 0x1d)
                ackEliciting = true;
            switch (type)
            {
                case 0x00, 0x01:
                    break;
                case 0x02, 0x03:
                    r.varint();
                    r.varint();
                    const ranges = r.varint();
                    r.varint();
                    foreach (_; 0 .. ranges)
                    {
                        r.varint();
                        r.varint();
                        if (r.bad)
                            return false;
                    }
                    if (type == 0x03)
                        foreach (_; 0 .. 3)
                            r.varint();
                    break;
                case 0x04:
                    r.varint();
                    goto case;
                case 0x05, 0x11, 0x15:
                    r.varint();
                    goto case;
                case 0x10, 0x12, 0x13, 0x14, 0x16, 0x17, 0x19:
                    r.varint();
                    break;
                case 0x06:
                    const offset = r.varint();
                    auto octets = r.octets(r.varint());
                    const have = cryptoOffset[level];
                    if (r.bad || offset > have || offset + octets.length <= have)
                        break; // a repeat; gaps do not happen here
                    octets = octets[cast(size_t)(have - offset) .. $];
                    cryptoOffset[level] += octets.length;
                    if (!tls.feed(level, octets) || !run())
                        return false;
                    break;
                case 0x07:
                    cast(void) r.octets(r.varint());
                    break;
                case 0x08: .. case 0x0f:
                    const id = r.varint(), offset = type & 4 ? r.varint() : 0;
                    auto octets = r.octets(type & 2 ? r.varint() : r.left.length);
                    if (r.bad || id != 0 || offset != arrivedLength || octets.length > arrived.length - arrivedLength)
                        break;
                    arrived[arrivedLength .. arrivedLength + octets.length] = octets[];
                    arrivedLength += octets.length;
                    if (level == Level.early)
                        arrivedEarly += octets.length;
                    arrivedAll |= type & 1;
                    break;
                case 0x18:
                    r.varint();
                    r.varint();
                    cast(void) r.octets(r.octet());
                    cast(void) r.octets(16);
                    break;
                case 0x1a, 0x1b:
                    cast(void) r.octets(8);
                    break;
                case 0x1c, 0x1d:
                    closeCode = r.varint();
                    return false;
                case 0x1e:
                    confirmed = true;
                    break;
                default:
                    return false;
            }
        }
        return !r.bad;
    }

    /// What the ID in a client's first Initial is, for `accept`.
    static const(ubyte)[] destinationOf(return scope const(ubyte)[] datagram)
        => datagram[6 .. 6 + datagram[5]];
}
