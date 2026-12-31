#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_misuse"
    targetType "executable"
    targetPath "build"
    platforms "linux" "osx"
    dependency "http-tls-support" path="support"
    dependency "sparkles:event-horizon" path="../../../.."
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Three ways to misuse libssl that an HTTP client on fibers would meet, each
 * reproduced and asserted (`docs/research/http/tls.md`):
 *
 * $(LIST
 *   $(ITEM the error queue belongs to the thread: when a fiber parks between a
 *     failed call and `SSL_get_error`, OpenSSL 3.x reports the failure on another
 *     fiber's healthy connection; 4.x classifies per connection, but the queue's
 *     text is still the neighbour's)
 *   $(ITEM a connection cut without `close_notify` is distinguishable from a clean
 *     end only until `SSL_OP_IGNORE_UNEXPECTED_EOF` is set, which decides whether a
 *     close-delimited HTTP/1.1 body may be believed)
 *   $(ITEM a read can owe the peer a write: a `KeyUpdate` that asks for an answer
 *     leaves the answer inside libssl until the next `SSL_write`)
 * )
 *
 * ---
 * dub run --single misuse.d -b checked
 * ---
 */
module http_tls_misuse;

import core.stdc.stdio : printf;

import openssl_shim;
import sparkles.event_horizon.io : yieldNow;
import sparkles.event_horizon.sched : Sched;
import tls_engine;

__gshared ubyte[maxWireRecord * 2] scratch;

/// A connected client and server over `BIO_s_mem`.
struct Pair
{
@nogc nothrow:
    Engine client, server;

    bool connect(SSL_CTX* cctx, SSL_CTX* sctx)
    {
        if (!client.open(cctx, true, Carrier.memory, "sni.test") || !server.open(sctx, false, Carrier.memory))
            return false;
        Step c = client.handshake(), s = Step.wantInput;
        foreach (_; 0 .. 4)
        {
            carry(client, server, scratch[], () { s = server.handshake(); });
            carry(server, client, scratch[], () {
                size_t n;
                ubyte[1] none;
                c = c == Step.done ? client.read(none[], n) : client.handshake();
                if (c == Step.wantInput && SSL_is_init_finished(client.ssl))
                    c = Step.done;
            });
        }
        return c == Step.done && s == Step.done;
    }

    void close()
    {
        client.close();
        server.close();
    }
}

int main()
{
    Pki pki;
    assert(Pki.create(pki, "DNS:sni.test"));
    auto sctx = serverContext(pki);
    auto cctx = clientContext(pki, alpnH2Http1);
    assert(sctx !is null && cctx !is null);
    const v4 = OpenSSL_version_num() >= 0x4000_0000;
    printf("%s\n\n", OpenSSL_version(OPENSSL_VERSION));

    const ran = errorQueueAcrossPark(cctx, sctx, v4);
    truncation(cctx, sctx);
    keyUpdate(cctx, sctx);

    SSL_CTX_free(cctx);
    SSL_CTX_free(sctx);
    pki.destroy();
    printf("\nok: every claim held%s\n", ran ? "".ptr : " (the fiber part was skipped)".ptr);
    return 0;
}

/// Fiber A gets a bad record and parks before it classifies the failure;
/// fiber B, on the same thread, polls a healthy, idle connection meanwhile.
bool errorQueueAcrossPark(SSL_CTX* cctx, SSL_CTX* sctx, bool v4)
{
    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
    {
        printf("SKIP: no event loop backend here (errno %d)\n", created.error.code);
        return false;
    }
    scope (exit) sched.destroy();

    Pair broken, healthy;
    assert(broken.connect(cctx, sctx) && healthy.connect(cctx, sctx));

    // Bytes that are no TLS record, for A.
    static immutable ubyte[64] garbage = 0x41;
    assert(broken.client.feed(garbage[]) == garbage.length);

    int naive, disciplined;
    bool aFailed;
    auto r = sched.run(() {
        cast(void) sched.spawn(() {
            ubyte[16] buf;
            size_t n;
            ERR_clear_error();
            const ret = SSL_read_ex(broken.client.ssl, buf.ptr, buf.length, &n);
            // The mistake: something parks between the call and its
            // classification: a log write, a lock, a buffer lease.
            cast(void) yieldNow(sched);
            cast(void) yieldNow(sched);
            aFailed = ret <= 0;
        });
        cast(void) yieldNow(sched); // A has failed and is parked

        // B, without clearing: what a client written against one connection does.
        ubyte[16] buf;
        size_t n;
        const ret = SSL_read_ex(healthy.client.ssl, buf.ptr, buf.length, &n);
        naive = SSL_get_error(healthy.client.ssl, ret);

        // B again, as `Engine.run` does it: clear, call, classify, no park.
        disciplined = healthy.client.read(buf[], n);
    });
    assert(!r.hasError && aFailed);

    printf("error queue across a park\n");
    printf("  idle healthy connection, queue holds a neighbour's error: %s\n",
        naive == SSL_ERROR_SSL ? "SSL_ERROR_SSL (a false fatal error)".ptr : "SSL_ERROR_WANT_READ".ptr);
    printf("  same connection, clear + call + classify in one step:     %s\n",
        disciplined == Step.wantInput ? "wantInput".ptr : "wrong".ptr);
    assert(naive == (v4 ? SSL_ERROR_WANT_READ : SSL_ERROR_SSL));
    assert(disciplined == Step.wantInput);
    broken.close();
    healthy.close();
    return true;
}

/// The peer sends a response with neither length nor chunking, then its
/// connection ends, with or without `close_notify`.
void truncation(SSL_CTX* cctx, SSL_CTX* sctx) @nogc nothrow
{
    static immutable body_ = "HTTP/1.1 200 OK\r\n\r\npartial";

    // Returns how the client saw the stream end.
    static Step endOf(SSL_CTX* cctx, SSL_CTX* sctx, bool notify, bool ignore) @nogc nothrow
    {
        Pair p;
        assert(p.connect(cctx, sctx));
        scope (exit) p.close();
        if (ignore)
            SSL_set_options(p.client.ssl, SSL_OP_IGNORE_UNEXPECTED_EOF);
        size_t n;
        assert(p.server.write(cast(const(ubyte)[]) body_, n) == Step.done);
        if (notify)
            cast(void) p.server.shutdown();
        size_t got;
        Step last;
        ubyte[256] buf;
        void drain()
        {
            do
            {
                size_t k;
                last = p.client.read(buf[got .. $], k);
                got += k;
            }
            while (last == Step.done);
        }
        carry(p.server, p.client, scratch[], &drain);
        p.client.feedEof(); // recv returned 0
        drain();
        assert(buf[0 .. got] == cast(const(ubyte)[]) body_); // the bytes are the same every time
        return last;
    }

    const clean = endOf(cctx, sctx, true, false);
    const cut = endOf(cctx, sctx, false, false);
    const masked = endOf(cctx, sctx, false, true);
    assert(clean == Step.closed && cut == Step.truncated && masked == Step.closed);
    printf("\nthe same %zu response bytes, then the end of the connection\n", body_.length);
    printf("  close_notify:                                 clean end\n");
    printf("  TCP FIN only:                                 truncated\n");
    printf("  TCP FIN only, SSL_OP_IGNORE_UNEXPECTED_EOF:   clean end (indistinguishable)\n");
}

/// TLS 1.3: the server updates its keys and asks the client to do the same.
void keyUpdate(SSL_CTX* cctx, SSL_CTX* sctx) @nogc nothrow
{
    static size_t requestOnWire(ref Pair p) @nogc nothrow
    {
        static immutable ubyte[10] request = 'x';
        size_t n;
        assert(p.client.write(request[], n) == Step.done && n == request.length);
        return carry(p.client, p.server, scratch[], () {
            ubyte[32] buf;
            size_t k;
            while (p.server.read(buf[], k) == Step.done) {}
        });
    }

    Pair p;
    assert(p.connect(cctx, sctx));
    scope (exit) p.close();
    const usual = requestOnWire(p);

    assert(SSL_key_update(p.server.ssl, SSL_KEY_UPDATE_REQUESTED) == 1);
    assert(p.server.handshake() == Step.done); // sends the KeyUpdate
    Step afterRead;
    size_t plain;
    assert(carry(p.server, p.client, scratch[], () {
        ubyte[32] buf;
        afterRead = p.client.read(buf[], plain);
    }) > 0);
    // The read delivered nothing, produced nothing, and owes an answer.
    assert(afterRead == Step.wantInput && plain == 0);
    assert(p.client.take(scratch[]).length == 0);
    assert(SSL_get_key_update_type(p.client.ssl) != SSL_KEY_UPDATE_NONE);
    const withAnswer = requestOnWire(p);
    assert(withAnswer > usual);
    assert(requestOnWire(p) == usual);
    printf("\nKeyUpdate asking for an answer: the read returns wantInput and no output;\n");
    printf("  the next 10-byte write is %zu bytes on the wire instead of %zu\n", withAnswer, usual);
}
