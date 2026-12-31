#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_ktls_probe"
    targetType "executable"
    targetPath "build"
    platforms "linux"
    dependency "http-tls-support" path="support"
    dependency "sparkles:base" path="../../../.."
    dependency "sparkles:event-horizon" path="../../../.."
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Kernel TLS under completion-based I/O (`docs/research/http/tls.md`, kernel TLS).
 *
 * First, on any host: with `SSL_OP_ENABLE_KTLS`, libssl offers the traffic keys to
 * its `BIO` and not to a socket, so the engine's own `BIO_METHOD` receives them,
 * sequence number included, ready for `setsockopt`. The program checks them
 * against the keys it derives itself from the logged traffic secrets.
 *
 * Then, where the kernel has the module: the handshake runs in memory, with no
 * socket. The client's traffic keys are handed to the kernel (`TCP_ULP`, `SOL_TLS`) and its application data goes
 * through plain io_uring `send` and `recv`, while the server end stays in
 * userspace: that the two understand each other shows that a sans-I/O engine
 * can hand over to kTLS without giving libssl the descriptor.
 *
 * Then the part that a plain `recv` cannot do: a record that is not application
 * data (a KeyUpdate, `close_notify`) fails the ring's `recv` with `EIO`, has to
 * be fetched with `recvmsg` and a control buffer, and after a KeyUpdate nothing
 * more can be read (`EKEYEXPIRED`) until userspace has installed the next key.
 *
 * Prints `SKIP:` and exits 0 where the kernel has no `tls` module. Loading it
 * needs `CAP_NET_ADMIN`; an unprivileged `setsockopt` does not.
 *
 * ---
 * dub run --single ktls-probe.d -b checked
 * ---
 */
module http_tls_ktls_probe;

import core.lifetime : move;
import core.stdc.errno : EIO, ENOENT, errno;
import core.stdc.stdio : printf;
import core.stdc.string : strerror;
import core.sys.posix.arpa.inet : htonl;
import core.sys.posix.netinet.in_ : INADDR_LOOPBACK, sockaddr_in;
import core.sys.posix.sys.socket;
import core.sys.posix.sys.uio : iovec;

import openssl_shim;
import sparkles.base.buffer : HeapBuffer;
import sparkles.event_horizon.io;
import sparkles.event_horizon.sched : Sched;
import tls_engine;

// linux/tls.h and linux/tcp.h, which ImportC would have to read for ten names.
enum TCP_ULP = 31, IPPROTO_TCP = 6, SOL_TLS = 282, TLS_TX = 1, TLS_RX = 2, TLS_GET_RECORD_TYPE = 2;
enum EKEYEXPIRED = 127, EBUSY = 16;

/// `struct tls12_crypto_info_aes_gcm_128`.
struct AesGcm128
{
    ushort version_ = 0x0304; // TLS 1.3
    ushort cipher = 51;       // TLS_CIPHER_AES_GCM_128
    ubyte[8] iv;
    ubyte[16] key;
    ubyte[4] salt;
    ubyte[8] sequence;
}

static assert(AesGcm128.sizeof == 40);

// ── TLS 1.3 key schedule, the part after the handshake (RFC 8446, 7.1–7.3) ──

/// HKDF-Expand-Label for outputs of at most one SHA-256 block.
void expandLabel(in ubyte[32] secret, scope const(char)[] label, ubyte[] into) @nogc nothrow
{
    assert(into.length <= 32);
    ubyte[64] info;
    size_t n;
    void put(ubyte b) { info[n++] = b; }

    put(0);
    put(cast(ubyte) into.length);
    put(cast(ubyte) (6 + label.length));
    foreach (c; "tls13 ")
        put(c);
    foreach (c; label)
        put(c);
    put(0); // empty context
    put(1); // T(1)
    ubyte[32] block;
    uint len;
    HMAC(EVP_sha256(), secret.ptr, 32, info.ptr, n, block.ptr, &len);
    into[] = block[0 .. into.length];
}

AesGcm128 keysOf(in ubyte[32] secret) @nogc nothrow
{
    AesGcm128 k;
    ubyte[12] iv;
    expandLabel(secret, "key", k.key[]);
    expandLabel(secret, "iv", iv[]);
    k.salt = iv[0 .. 4];
    k.iv = iv[4 .. 12];
    return k; // the sequence number starts at 0
}

__gshared ubyte[32] clientSecret, serverSecret;

private extern (C) void keylog(const(SSL)*, const(char)* line) @nogc nothrow
{
    static immutable names = ["CLIENT_TRAFFIC_SECRET_0 ", "SERVER_TRAFFIC_SECRET_0 "];
    foreach (which, name; names)
    {
        size_t i;
        while (i < name.length && line[i] == name[i])
            ++i;
        if (i != name.length)
            continue;
        i += 64 + 1; // the client random, a space
        auto into = which == 0 ? &clientSecret : &serverSecret;
        foreach (j, ref b; *into)
            b = cast(ubyte) (nibble(line[i + 2 * j]) << 4 | nibble(line[i + 2 * j + 1]));
    }
}

ubyte nibble(char c) @safe pure nothrow @nogc => cast(ubyte) (c <= '9' ? c - '0' : (c | 0x20) - 'a' + 10);

// ── the socket side ─────────────────────────────────────────────────────────

/// One record with its type, by `recvmsg` and a control buffer.
struct Record
{
    ubyte type;
    ptrdiff_t length;
    ubyte[64] data;
}

Record recvRecord(int fd)
{
    Record r;
    align(size_t.sizeof) ubyte[64] control;
    auto iov = iovec(r.data.ptr, r.data.length);
    msghdr msg;
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.ptr;
    msg.msg_controllen = control.length;
    r.length = recvmsg(fd, &msg, 0);
    if (r.length >= 0)
        for (auto c = CMSG_FIRSTHDR(&msg); c !is null; c = CMSG_NXTHDR(&msg, c))
            if (c.cmsg_level == SOL_TLS && c.cmsg_type == TLS_GET_RECORD_TYPE)
                r.type = *cast(ubyte*) CMSG_DATA(c);
    return r;
}

__gshared AesGcm128[2] offered; // [0] receive, [1] transmit
__gshared uint offers;

private bool takeKeys(ref Engine, bool transmit, const(void)* info) @nogc nothrow
{
    offered[transmit] = *cast(const(AesGcm128)*) info;
    ++offers;
    return true;
}

/// libssl's kTLS hand-over, caught by a BIO that has no descriptor.
void keysThroughBio(SSL_CTX* cctx, SSL_CTX* sctx) @nogc nothrow
{
    static __gshared ubyte[maxWireRecord * 2] room, scratch;
    Engine c, s;
    assert(c.open(cctx, true, Carrier.window, "sni.test") && s.open(sctx, false, Carrier.memory));
    scope (exit)
    {
        c.close();
        s.close();
    }
    SSL_set_options(c.ssl, SSL_OP_ENABLE_KTLS);
    c.onKernelKeys = &takeKeys;
    c.lendOutput(room[]);
    Step cs = c.handshake(), ss;
    carry(c, s, scratch[], () { ss = s.handshake(); });
    carry(s, c, scratch[], () { cs = c.handshake(); });
    carry(c, s, scratch[], () { ss = s.handshake(); });
    assert(cs == Step.done && ss == Step.done);
    if (offers == 0)
    {
        printf("this OpenSSL was built without kTLS: no keys offered to the BIO\n");
        return;
    }
    assert(offers == 2 && offered[1] == keysOf(clientSecret) && offered[0] == keysOf(serverSecret));
    size_t n;
    static immutable hello = cast(immutable ubyte[]) "hello";
    assert(c.write(hello, n) == Step.done && c.take(null) == hello);
    printf("libssl offered both traffic keys to a BIO without a descriptor, then wrote plaintext to it\n");
}

int main()
{
    Pki pki;
    assert(Pki.create(pki, "DNS:sni.test"));
    auto sctx = serverContext(pki), cctx = clientContext(pki, alpnH2Http1);
    assert(SSL_CTX_set_ciphersuites(cctx, "TLS_AES_128_GCM_SHA256") == 1);
    // A session ticket is a record under the traffic keys: it would move the
    // server's sequence number off zero before the hand-over below.
    SSL_CTX_set_num_tickets(sctx, 0);
    SSL_CTX_set_keylog_callback(cctx, &keylog);
    scope (exit)
    {
        SSL_CTX_free(cctx);
        SSL_CTX_free(sctx);
        pki.destroy();
    }
    keysThroughBio(cctx, sctx);

    // A connected loopback pair.
    const listenFd = socket(AF_INET, SOCK_STREAM, 0);
    sockaddr_in a;
    a.sin_family = AF_INET;
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t len = a.sizeof;
    const clientFd = socket(AF_INET, SOCK_STREAM, 0);
    if (listenFd < 0 || bind(listenFd, cast(sockaddr*) &a, a.sizeof) != 0 || listen(listenFd, 1) != 0
        || getsockname(listenFd, cast(sockaddr*) &a, &len) != 0
        || connect(clientFd, cast(sockaddr*) &a, a.sizeof) != 0)
    {
        printf("SKIP: no loopback connection\n");
        return 0;
    }
    auto client = Stream(clientFd), server = Stream(accept(listenFd, null, null));
    cast(void) Stream(listenFd); // closes it
    scope (exit)
    {
        client.close();
        server.close();
    }

    if (setsockopt(clientFd, IPPROTO_TCP, TCP_ULP, "tls".ptr, 3) != 0)
    {
        printf("SKIP: the kernel offers no TLS upper-layer protocol: %s%s\n", strerror(errno),
            errno == ENOENT ? " (module tls not loaded; loading it needs CAP_NET_ADMIN)".ptr : "".ptr);
        return 0;
    }

    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
    {
        printf("SKIP: no event loop backend here (errno %d)\n", created.error.code);
        return 0;
    }
    scope (exit) sched.destroy();

    // The handshake, in memory: a TLS connection does not care what carried it.
    static __gshared ubyte[maxWireRecord * 2] scratch;
    Engine c, s;
    assert(c.open(cctx, true, Carrier.memory, "sni.test") && s.open(sctx, false, Carrier.memory));
    Step cs = c.handshake(), ss;
    carry(c, s, scratch[], () { ss = s.handshake(); });
    carry(s, c, scratch[], () { cs = c.handshake(); });
    carry(c, s, scratch[], () { ss = s.handshake(); });
    assert(cs == Step.done && ss == Step.done);

    // The hand-over: the client's keys go to the kernel; its engine is done.
    const tx = keysOf(clientSecret);
    auto rx = keysOf(serverSecret);
    if (setsockopt(clientFd, SOL_TLS, TLS_TX, &tx, tx.sizeof) != 0
        || setsockopt(clientFd, SOL_TLS, TLS_RX, &rx, rx.sizeof) != 0)
    {
        printf("SKIP: the kernel refuses TLS 1.3 AES-128-GCM: %s\n", strerror(errno));
        return 0;
    }
    c.close();
    printf("handshake in memory, then TLS_TX and TLS_RX on the client's socket\n");

    auto ran = sched.run(() {
        /// The userspace server's traffic, through the ring.
        void toClient(scope void delegate() produce)
        {
            produce();
            auto wire = s.take(scratch[]);
            HeapBuffer!ubyte b;
            b ~= wire;
            auto w = server.send(move(b));
            assert(!w.res.hasError && w.res.value == wire.length);
        }

        // Client to server: a plain ring send leaves as a TLS record.
        HeapBuffer!ubyte request;
        request ~= cast(const(ubyte)[]) "GET / HTTP/1.1\r\n\r\n";
        auto sent = client.send(move(request));
        assert(!sent.res.hasError);
        HeapBuffer!ubyte cipher;
        cipher.length = 4096;
        auto got = server.recv(move(cipher));
        assert(!got.res.hasError);
        printf("  ring send of %u plaintext bytes: %u bytes on the wire\n", sent.res.value, got.res.value);
        s.feed(got.buf[][0 .. got.res.value]);
        ubyte[64] plain;
        size_t n;
        assert(s.read(plain[], n) == Step.done && plain[0 .. n] == cast(const(ubyte)[]) "GET / HTTP/1.1\r\n\r\n");

        IoResultOf ringRecv()
        {
            HeapBuffer!ubyte b;
            b.length = 65_536;
            auto r = client.recv(move(b));
            IoResultOf o;
            if (r.res.hasError)
                o.error = r.res.error.code;
            else
            {
                o.length = r.res.value;
                o.head[0 .. o.length < 64 ? o.length : 64] = r.buf[][0 .. o.length < 64 ? o.length : 64];
            }
            return o;
        }

        // Server to client: two records arrive as plaintext from a ring recv.
        toClient(() {
            assert(s.write(cast(const(ubyte)[]) "first ", n) == Step.done);
            assert(s.write(cast(const(ubyte)[]) "second", n) == Step.done);
        });
        const data = ringRecv();
        assert(data.error == 0 && data.head[0 .. data.length] == cast(const(ubyte)[]) "first second");
        printf("  ring recv: %zu plaintext bytes out of two records\n", data.length);

        // A KeyUpdate, then data under the next key.
        toClient(() {
            assert(SSL_key_update(s.ssl, SSL_KEY_UPDATE_NOT_REQUESTED) == 1);
            assert(s.write(cast(const(ubyte)[]) "rekeyed", n) == Step.done);
        });
        const blocked = ringRecv();
        printf("  ring recv at a KeyUpdate record: %s\n", strerror(blocked.error));
        assert(blocked.error == EIO);
        const update = recvRecord(client.fd);
        assert(update.type == 22 && update.length == 5 && update.data[0] == 24);
        printf("  recvmsg with a control buffer: record type %u, handshake message %u (KeyUpdate)\n",
            update.type, update.data[0]);
        const expired = ringRecv();
        printf("  ring recv before the next key is installed: %s\n",
            expired.error ? strerror(expired.error) : "data".ptr);

        ubyte[32] next;
        expandLabel(serverSecret, "traffic upd", next[]);
        rx = keysOf(next);
        if (setsockopt(client.fd, SOL_TLS, TLS_RX, &rx, rx.sizeof) != 0)
        {
            assert(errno == EBUSY);
            printf("  this kernel cannot replace a key: the connection ends here\n");
            return;
        }
        assert(expired.error == EKEYEXPIRED);
        const after = ringRecv();
        assert(after.error == 0 && after.head[0 .. after.length] == cast(const(ubyte)[]) "rekeyed");
        printf("  ring recv after TLS_RX with the next key: \"rekeyed\"\n");

        // close_notify is a control record too; so a plain recv never sees a
        // clean end of the TLS stream as 0, which is what a bare FIN gives.
        toClient(() { cast(void) s.shutdown(); });
        assert(ringRecv().error == EIO);
        const alert = recvRecord(client.fd);
        assert(alert.type == 21 && alert.length == 2 && alert.data[1] == 0);
        printf("  close_notify: EIO from the ring, record type %u from recvmsg\n", alert.type);
    });
    assert(!ran.hasError);
    s.close();
    printf("ok\n");
    return 0;
}

/// What one ring `recv` returned.
struct IoResultOf
{
    int error;
    size_t length;
    ubyte[64] head;
}
