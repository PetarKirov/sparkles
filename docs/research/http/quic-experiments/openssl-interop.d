#!/usr/bin/env dub
/+ dub.sdl:
    name "http_quic_openssl_interop"
    targetType "executable"
    targetPath "build"
    platforms "posix"
    dependency "http-quic-support" path="support"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * The D endpoint of `tls-handshake.d` against another implementation: OpenSSL's
 * own QUIC client and server, in one process, over datagram queues in memory.
 *
 * `tls-handshake.d` has the endpoint on both sides, so a mistake made twice
 * would cancel out. Here each packet must satisfy a stack written by others:
 * header form, packet numbers, key derivation, header protection, coalescing,
 * padding, transport parameters and stream frames.
 *
 * Needs OpenSSL 3.5 or later; AWS-LC contains no QUIC transport.
 * Backs `docs/research/http/quic.md`.
 */
module http_quic_openssl_interop;

import core.stdc.stdio : printf;
import core.time : MonoTime, msecs;

import openssl_shim;
import quic_endpoint;
import quic_tls : Level;
import tls_engine : clientContext, Pki, serverContext;

@nogc nothrow:

__gshared uint failures;

bool claim(bool holds, const(char)* what)
{
    if (!holds)
    {
        ++failures;
        printf("FAILED: %s\n", what);
    }
    return holds;
}

immutable ubyte[] alpnH3 = cast(immutable ubyte[]) "\x02h3";
immutable ubyte[] question = cast(immutable ubyte[]) "GET / over stream 0";
immutable ubyte[] answer = cast(immutable ubyte[]) "an answer";

extern (C) int selectH3(SSL*, const(ubyte)** out_, ubyte* outLength, const(ubyte)* offered, uint n, void*)
    => SSL_select_next_proto(cast(ubyte**) out_, outLength, alpnH3.ptr, cast(uint) alpnH3.length, offered, n)
        == OPENSSL_NPN_NEGOTIATED ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;

__gshared SSL_SESSION* ticket;

extern (C) int saveTicket(SSL*, SSL_SESSION* s)
{
    if (ticket !is null)
        SSL_SESSION_free(ticket);
    ticket = s;
    return 1;
}

__gshared Endpoint ours;
__gshared ubyte[2048] wire;

int main()
{
    printf("%s\n\n", OpenSSL_version(OPENSSL_VERSION));
    static if (!qx_openssl)
    {
        printf("skipped: this library has no QUIC transport to test against\n");
        return 0;
    }
    else
    {
        Pki pki;
        claim(Pki.create(pki, "DNS:sni.test"), "an in-memory CA and server certificate");
        auto tlsClient = clientContext(pki, alpnH3), tlsServer = serverContext(pki);
        SSL_CTX_set_alpn_select_cb(tlsServer, &selectH3, null);
        tx_ctx_set_session_cache_mode(tlsClient, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
        SSL_CTX_sess_set_new_cb(tlsClient, &saveTicket);

        // ── our client, OpenSSL's server ────────────────────────────────────
        auto quicServer = SSL_CTX_new(OSSL_QUIC_server_method());
        claim(SSL_CTX_use_certificate(quicServer, pki.cert) == 1 && SSL_CTX_use_PrivateKey(quicServer, pki.key) == 1,
            "a context for OpenSSL's QUIC server");
        SSL_CTX_set_alpn_select_cb(quicServer, &selectH3, null);
        foreach (round; 0 .. 2)
        {
            BIO* near, far;
            BIO_ADDR* them;
            claim(qx_dgram_pair(&near, &far, &them) == 1, "a datagram pair");
            auto listener = SSL_new_listener(quicServer, SSL_LISTENER_FLAG_NO_VALIDATE);
            SSL_set_bio(listener, far, far);
            SSL_set_blocking_mode(listener, 0);
            claim(SSL_listen(listener) == 1, "OpenSSL listens");

            ours = Endpoint.init;
            ours.payload = question;
            auto resume = ticket;
            ticket = null;
            claim(ours.connect(tlsClient, "sni.test", resume, false), "our client opens");
            Talk talk;
            const ok = pump(near, them, () {
                SSL_handle_events(listener);
                if (talk.ssl is null)
                {
                    talk.ssl = SSL_accept_connection(listener, SSL_ACCEPT_CONNECTION_NO_BLOCK);
                    if (talk.ssl is null)
                        return false;
                }
                return talk.step(answer, question);
            });
            const resumed = SSL_session_reused(ours.tls.ssl) == 1;
            claim(ok && ours.arrived[0 .. ours.arrivedLength] == answer, "our client and OpenSSL's server exchange a stream");
            claim(resumed == (round == 1), "the second connection resumes with the ticket of the first");
            printf("our client -> OpenSSL's server: %s%s, %zu datagrams up, %zu down, %zu packets refused\n",
                ok ? "complete".ptr : "FAILED".ptr, resumed ? ", resumed".ptr : "".ptr, ours.sent.datagrams,
                ours.received.datagrams, ours.undecryptable);
            if (ours.closeCode != ulong.max)
                printf("  CONNECTION_CLOSE 0x%llx\n", ours.closeCode);
            ours.close();
            if (resume !is null)
                SSL_SESSION_free(resume);
            SSL_free(talk.ssl);
            SSL_free(listener);
            BIO_free(near);
            BIO_ADDR_free(them);
        }

        // ── OpenSSL's client, our server ────────────────────────────────────
        {
            auto quicClient = SSL_CTX_new(OSSL_QUIC_client_method());
            claim(X509_STORE_add_cert(SSL_CTX_get_cert_store(quicClient), pki.ca) == 1, "the client trusts our CA");
            SSL_CTX_set_verify(quicClient, SSL_VERIFY_PEER, null);
            BIO* near, far;
            BIO_ADDR* them;
            claim(qx_dgram_pair(&near, &far, &them) == 1, "a datagram pair");
            auto us = qx_our_address();
            Talk talk;
            talk.ssl = SSL_new(quicClient);
            SSL_set_bio(talk.ssl, far, far);
            SSL_set_blocking_mode(talk.ssl, 0);
            SSL_set_alpn_protos(talk.ssl, alpnH3.ptr, cast(uint) alpnH3.length);
            claim(tx_set_sni(talk.ssl, "sni.test") == 1 && SSL_set1_host(talk.ssl, "sni.test") == 1
                && SSL_set1_initial_peer_addr(talk.ssl, us) == 1, "OpenSSL's client is configured");
            SSL_set_connect_state(talk.ssl);

            ours = Endpoint.init;
            ours.payload = answer;
            // The first datagram tells which connection ID the client chose.
            cast(void) SSL_do_handshake(talk.ssl);
            ERR_clear_error();
            const n = qx_dgram_receive(near, wire.ptr, wire.length);
            if (claim(n >= 1200 && ours.accept(tlsServer, Endpoint.destinationOf(wire[0 .. n])), "our server opens"))
            {
                ours.receive(wire[0 .. n]);
                const ok = pump(near, them, () => talk.step(question, answer));
                claim(ok && ours.arrived[0 .. ours.arrivedLength] == question, "OpenSSL's client and our server exchange a stream");
                printf("OpenSSL's client -> our server: %s, %zu datagrams up, %zu down, %zu packets refused\n",
                    ok ? "complete".ptr : "FAILED".ptr, ours.received.datagrams, ours.sent.datagrams, ours.undecryptable);
                if (ours.closeCode != ulong.max)
                    printf("  CONNECTION_CLOSE 0x%llx\n", ours.closeCode);
            }
            ours.close();
            SSL_free(talk.ssl);
            BIO_free(near);
            BIO_ADDR_free(us);
            BIO_ADDR_free(them);
            SSL_CTX_free(quicClient);
        }
        SSL_CTX_free(quicServer);
        SSL_CTX_free(tlsClient);
        SSL_CTX_free(tlsServer);
        printf(failures == 0 ? "\nok: every claim held\n" : "\n%u claims failed\n", failures);
        return failures != 0;
    }
}

static if (qx_openssl):

/// Moves datagrams both ways until `done`, or for five seconds at most: OpenSSL's
/// side has real timers.
bool pump(BIO* bio, BIO_ADDR* them, scope bool delegate() @nogc nothrow theirs)
{
    const end = MonoTime.currTime + 5_000.msecs;
    while (MonoTime.currTime < end && !ours.failed)
    {
        for (;;)
        {
            auto d = ours.poll(wire[]);
            if (d.length == 0)
                break;
            if (!qx_dgram_send(bio, d.ptr, d.length, them))
                return false;
        }
        const done = theirs();
        for (;;)
        {
            const n = qx_dgram_receive(bio, wire.ptr, wire.length);
            if (n == 0)
                break;
            ours.receive(wire[0 .. n]);
        }
        if (done && ours.confirmed && ours.arrivedAll)
            return true;
    }
    return false;
}

/// Exchanges stream 0 with OpenSSL's side of a connection. A server reads first:
/// writing first would open a stream of its own.
struct Talk
{
@nogc nothrow:
    SSL* ssl;
    size_t got;
    bool wrote;
    ubyte[64] text;

    bool step(scope const(ubyte)[] say, scope const(ubyte)[] expect)
    {
        SSL_handle_events(ssl);
        if (!wrote && (!SSL_is_server(ssl) || got == expect.length))
        {
            size_t n;
            wrote = SSL_write_ex2(ssl, say.ptr, say.length, SSL_WRITE_FLAG_CONCLUDE, &n) == 1;
        }
        size_t n;
        if (got < expect.length && SSL_read_ex(ssl, text.ptr + got, text.length - got, &n) == 1)
            got += n;
        ERR_clear_error();
        return wrote && text[0 .. got] == expect;
    }
}
