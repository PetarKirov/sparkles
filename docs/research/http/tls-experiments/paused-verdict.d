#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_paused_verdict"
    targetType "executable"
    targetPath "build"
    platforms "posix"
    dependency "http-tls-support" path="support"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * A client handshake that pauses at the server's certificate until somebody else
 * says whether it is trusted, as macOS, Windows and Android require
 * (`docs/research/http/tls.md`). OpenSSL calls this `SSL_set_retry_verify`,
 * AWS-LC `ssl_verify_retry`.
 *
 * For TLS 1.2 and 1.3 it asserts what an engine built on the pause relies on:
 *
 * $(LIST
 *   $(ITEM the step is told apart from an error, and repeating the handshake
 *     without a verdict gives the same step again, however often)
 *   $(ITEM while it waits the client sends nothing, and takes no more input than
 *     what it had asked for; the rest of the server's flight stays with the caller)
 *   $(ITEM the chain can be read during the pause, and is the server's, leaf first)
 *   $(ITEM an accepting verdict completes the handshake; a refusing one ends it
 *     with the alert that the verdict chose, and the server sees that alert)
 *   $(ITEM a resumed session asks for no verdict)
 *   $(ITEM a connection dropped during the pause gives back all of its memory)
 * )
 *
 * ---
 * dub run --single paused-verdict.d -b checked
 * PKG_CONFIG_PATH=$(nix build --print-out-paths --no-link nixpkgs#aws-lc.dev)/lib/pkgconfig \
 *     dub run --single paused-verdict.d -b checked   # the same with AWS-LC
 * ---
 */
module http_tls_paused_verdict;

import core.stdc.stdio : printf;

import alloc_meter;
import openssl_shim;
import tls_engine;

@nogc nothrow:

__gshared ubyte[maxWireRecord * 2] scratch;
__gshared ubyte[4096] der, sent;

/// What the system said, for the one connection of this program that waits.
__gshared int verdict = -1, alertOfRefusal = SSL3_AD_CERTIFICATE_UNKNOWN;
__gshared uint asked;

extern (C) int decide(SSL*, int* alert)
{
    ++asked;
    *alert = alertOfRefusal;
    return verdict;
}

__gshared SSL_SESSION* savedSession;

extern (C) int saveSession(SSL*, SSL_SESSION* s)
{
    if (savedSession !is null)
        SSL_SESSION_free(savedSession);
    savedSession = s;
    return 1; // keep the reference
}

/// One connection, driven by hand.
struct Pair
{
@nogc nothrow:
    Engine client, server;
    Step c = Step.wantInput, s = Step.wantInput;

    void open(SSL_CTX* cctx, SSL_CTX* sctx, SSL_SESSION* resume = null)
    {
        assert(client.open(cctx, true, Carrier.memory, "sni.test"));
        assert(server.open(sctx, false, Carrier.memory));
        if (resume !is null)
            assert(SSL_set_session(client.ssl, resume) == 1);
        c = client.handshake();
    }

    /// Carries bytes until neither side has any; returns those of the client.
    size_t turn()
    {
        size_t up;
        foreach (_; 0 .. 6)
        {
            up += carry(client, server, scratch[], () {
                if (s == Step.wantInput)
                    s = server.handshake();
            });
            carry(server, client, scratch[], () {
                if (c == Step.wantInput)
                    c = client.handshake();
            });
        }
        return up;
    }

    /// The session tickets of TLS 1.3 come after the handshake; AWS-LC sends
    /// them with the server's first data.
    void exchange()
    {
        ubyte[1] one = 1;
        size_t n;
        assert(server.write(one[], n) == Step.done);
        carry(server, client, scratch[], () {
            ubyte[8] got;
            size_t m;
            cast(void) client.read(got[], m);
        });
    }

    void close(bool clean = true)
    {
        client.close(clean);
        server.close(clean);
    }
}

void check(int version_, const(char)* name, ref Pki pki, SSL_CTX* sctx)
{
    auto cctx = tx_ctx_new(null, TLS_client_method());
    scope (exit)
        SSL_CTX_free(cctx);
    tx_ctx_set_min_version(cctx, version_);
    tx_ctx_set_max_version(cctx, version_);
    tx_ctx_set_decider(cctx, &decide); // no authority is configured at all
    tx_ctx_set_session_cache_mode(cctx, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
    SSL_CTX_sess_set_new_cb(cctx, &saveSession);

    // Accepted, after a while.
    verdict = -1;
    asked = 0;
    Pair p;
    p.open(cctx, sctx);
    cast(void) p.turn();
    assert(p.c == Step.wantVerdict, "the handshake did not pause");
    foreach (_; 0 .. 3)
        assert(p.client.handshake() == Step.wantVerdict);
    assert(p.client.take(scratch[]).length == 0, "it sent something while it waited");
    assert(ERR_peek_error() == 0, "waiting left an error behind");
    const asks = asked;

    const depth = tx_chain_length(p.client.ssl);
    const n = tx_chain_der(p.client.ssl, 0, der.ptr, der.length);
    auto q = sent.ptr;
    const m = i2d_X509(pki.cert, null);
    assert(m <= sent.length && i2d_X509(pki.cert, &q) == m);
    assert(depth == 1 && n == m && der[0 .. n] == sent[0 .. m], "not the server's certificate");
    // The operating system wants the certificate, not a copy per question.
    const before = meter.allocs;
    cast(void) tx_chain_der(p.client.ssl, 0, der.ptr, der.length);
    const copies = meter.allocs - before;

    verdict = 1;
    p.c = p.client.handshake();
    cast(void) p.turn();
    assert(p.c == Step.done && p.s == Step.done);
    p.exchange();
    p.close();

    // Refused, with an alert of the verdict's choice.
    static immutable int[4] alerts = [SSL3_AD_CERTIFICATE_UNKNOWN, SSL3_AD_CERTIFICATE_EXPIRED,
        TLS1_AD_UNKNOWN_CA, SSL3_AD_BAD_CERTIFICATE];
    foreach (alert; alerts)
    {
        verdict = -1;
        alertOfRefusal = alert;
        Pair r;
        r.open(cctx, sctx);
        cast(void) r.turn();
        assert(r.c == Step.wantVerdict);
        verdict = 0;
        r.c = r.client.handshake();
        assert(r.c == Step.failed);
        cast(void) r.turn();
        // In TLS 1.3 the server has more to read before it sees the alert.
        assert(r.s == Step.failed, "the server was not told");
        assert(tx_err_reason(r.server.lastError) == SSL_AD_REASON_OFFSET + alert,
            "the server saw another alert");
        r.close(false);
    }

    // Resumed: the first verdict stands for the second connection.
    assert(savedSession !is null);
    verdict = -1;
    asked = 0;
    Pair again;
    again.open(cctx, sctx, savedSession);
    cast(void) again.turn();
    assert(again.c == Step.done && again.s == Step.done);
    assert(SSL_session_reused(again.client.ssl) == 1 && asked == 0);
    again.close();
    SSL_SESSION_free(savedSession);
    savedSession = null;

    // Dropped while it waits. The first run fills what the library caches.
    size_t lost;
    foreach (_; 0 .. 2)
    {
        const live = meter.live;
        Pair d;
        d.open(cctx, sctx);
        cast(void) d.turn();
        assert(d.c == Step.wantVerdict);
        d.close(false);
        lost = meter.live - live;
    }
    assert(lost == 0, "a connection dropped during the pause leaks");

    printf("%s  paused, asked %u times for 4 steps; %d-byte leaf read with %zu allocations; 4 alerts chosen; resumed without a question\n",
        name, asks, n, copies);
}

int main()
{
    if (!installMeter())
        return 1;
    printf("%s\n", OpenSSL_version(OPENSSL_VERSION));
    Pki pki;
    assert(Pki.create(pki, "DNS:sni.test"));
    auto sctx = serverContext(pki);
    check(TLS1_2_VERSION, "TLS 1.2", pki, sctx);
    check(TLS1_3_VERSION, "TLS 1.3", pki, sctx);
    SSL_CTX_free(sctx);
    pki.destroy();
    return 0;
}
