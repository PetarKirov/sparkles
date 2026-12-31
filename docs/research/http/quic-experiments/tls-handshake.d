#!/usr/bin/env dub
/+ dub.sdl:
    name "http_quic_tls_handshake"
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
 * One D endpoint, client and server, over the TLS-for-QUIC interface of OpenSSL
 * 3.5 or AWS-LC: complete, resumed and 0-RTT handshakes with real protected
 * packets, in one thread and with no socket.
 *
 * It answers these questions of `docs/research/http/quic.md`:
 *
 * $(LIST
 *   $(ITEM does one engine drive both roles, both libraries, with resumption and 0-RTT)
 *   $(ITEM in which order do the secrets appear)
 *   $(ITEM what does a handshake cost in allocations, octets and time)
 *   $(ITEM what does the TLS object keep once the handshake is done)
 *   $(ITEM who stops a replayed 0-RTT flight, and what happens to octets sent in a refused one)
 *   $(ITEM who notices CRYPTO data at the wrong level)
 * )
 */
module http_quic_tls_handshake;

import core.stdc.stdio : printf;
import core.time : MonoTime;

import alloc_meter : installMeter, meter, Meter;
import openssl_shim;
import packet_protection : Suite;
import quic_endpoint;
import quic_tls;
import tls_engine : clientContext, Pki, serverContext;

@nogc nothrow:

__gshared uint failures;

bool claim(bool holds, const(char)* what)
{
    if (!holds)
    {
        if (++failures <= 20)
            printf("FAILED: %s\n", what);
    }
    return holds;
}

__gshared Endpoint client, server;
__gshared SSL_SESSION* ticket; // the newest one received

extern (C) int saveTicket(SSL*, SSL_SESSION* s)
{
    if (ticket !is null)
        SSL_SESSION_free(ticket);
    ticket = s;
    return 1; // keep the reference
}

immutable ubyte[] alpnH3 = cast(immutable ubyte[]) "\x02h3";

extern (C) int selectH3(SSL*, const(ubyte)** out_, ubyte* outLength, const(ubyte)* offered, uint n, void*)
    => SSL_select_next_proto(cast(ubyte**) out_, outLength, alpnH3.ptr, cast(uint) alpnH3.length, offered, n)
        == OPENSSL_NPN_NEGOTIATED ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;

struct Contexts
{
    SSL_CTX* client, server;
}

Contexts contexts(ref Pki pki, const(char)* groups)
{
    auto c = Contexts(clientContext(pki, alpnH3), serverContext(pki));
    SSL_CTX_set_alpn_select_cb(c.server, &selectH3, null);
    tx_ctx_set_min_version(c.client, TLS1_3_VERSION);
    tx_ctx_set_min_version(c.server, TLS1_3_VERSION);
    if (groups !is null)
        claim(tx_ctx_set_groups(c.client, groups) == 1 && tx_ctx_set_groups(c.server, groups) == 1, "groups");
    tx_ctx_set_session_cache_mode(c.client, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
    SSL_CTX_sess_set_new_cb(c.client, &saveTicket);
    return c;
}

struct Outcome
{
    bool ok;
    Meter clientCost, serverCost;
    long ns;
    size_t keptClient, keptServer; // octets of heap each side holds at the end
}

immutable ubyte[] question = cast(immutable ubyte[]) "GET / over stream 0";
immutable ubyte[] answer = cast(immutable ubyte[]) "an answer";

/// Runs one connection to the end: handshake, one stream each way, tickets.
Outcome converse(ref Contexts ctx, SSL_SESSION* resume, bool early)
{
    Outcome o;
    client = Endpoint.init;
    server = Endpoint.init;
    client.payload = question;
    const start = MonoTime.currTime;
    auto m = meter;

    void charge(ref Meter to)
    {
        to.add(meter.since(m));
        m = meter;
    }

    if (!claim(client.connect(ctx.client, "sni.test", resume, early), "client opens"))
        return o;
    charge(o.clientCost);

    __gshared ubyte[datagramSize] wire;
    bool accepted;
    for (;;)
    {
        bool moved;
        for (;;)
        {
            auto d = client.poll(wire[]);
            charge(o.clientCost);
            if (d.length == 0)
                break;
            moved = true;
            if (!accepted)
            {
                accepted = claim(server.accept(ctx.server, Endpoint.destinationOf(d), true), "server opens");
                server.payload = answer;
            }
            server.receive(d);
            charge(o.serverCost);
        }
        for (;;)
        {
            auto d = server.poll(wire[]);
            charge(o.serverCost);
            if (d.length == 0)
                break;
            moved = true;
            client.receive(d);
            charge(o.clientCost);
        }
        if (!moved)
            break;
    }
    o.ns = (MonoTime.currTime - start).total!"nsecs";
    o.ok = !client.failed && !server.failed && client.confirmed && server.tls.complete
        && server.arrived[0 .. server.arrivedLength] == question && server.arrivedAll
        && client.arrived[0 .. client.arrivedLength] == answer && client.arrivedAll;
    o.keptClient = o.clientCost.live;
    o.keptServer = o.serverCost.live;
    return o;
}

void release()
{
    client.close();
    server.close();
}

const(char)* nameOf(Suite s) => s == Suite.aes128 ? "AES-128-GCM" : s == Suite.aes256 ? "AES-256-GCM" : "CHACHA20";

void printSecrets(ref const Tls t, const(char)* who)
{
    static immutable const(char)*[4] names = ["initial", "0-RTT", "handshake", "1-RTT"];
    printf("  %s:", who);
    foreach (order; 1 .. 7)
        foreach (l; 1 .. 4)
        {
            if (t.writeSecrets[l].order == order)
                printf(" %u:write %s", t.writeSecrets[l].call, names[l]);
            if (t.readSecrets[l].order == order)
                printf(" %u:read %s", t.readSecrets[l].call, names[l]);
        }
    printf("\n");
}

int main()
{
    claim(installMeter(), "the allocation hook installs before the library allocates");
    printf("%s\n\n", OpenSSL_version(OPENSSL_VERSION));
    Pki pki;
    claim(Pki.create(pki, "DNS:sni.test"), "an in-memory CA and server certificate");

    // ── the four kinds of handshake ─────────────────────────────────────────
    static struct Case
    {
        const(char)* name, groups;
        bool resume, early;
    }

    static immutable Case[5] cases = [
        Case("full, default group", null), Case("full, X25519", "X25519"),
        Case("resumed", "X25519", true), Case("resumed, 0-RTT", "X25519", true, true),
        Case("resumed, 0-RTT, default", null, true, true),
    ];
    printf("complete connection: handshake, a stream each way, tickets (P-256 certificate)\n");
    printf("%-24s %-12s %7s %7s %8s %8s %6s %6s %7s %7s %6s\n", "case".ptr, "suite".ptr, "allocC".ptr, "allocS".ptr,
        "KiB C".ptr, "KiB S".ptr, "B up".ptr, "B down".ptr, "dgrams".ptr, "0-RTT B".ptr, "us".ptr);
    foreach (ref const k; cases)
    {
        auto ctx = contexts(pki, k.groups);
        foreach (_; 0 .. 2)
        {
            claim(converse(ctx, null, false).ok, "seed connection");
            release();
        }
        enum rounds = 200;
        long total;
        Outcome o;
        foreach (i; 0 .. rounds)
        {
            // A ticket is used once: each connection takes the newest.
            auto t = ticket;
            ticket = null;
            o = converse(ctx, k.resume ? t : null, k.early);
            SSL_SESSION_free(t);
            claim(o.ok, k.name);
            claim((SSL_session_reused(client.tls.ssl) == 1) == k.resume, "resumption as asked");
            claim(ticket !is null, "a new ticket arrives");
            if (k.early)
                claim(qx_early_accepted(client.tls.ssl) == 1 && qx_early_accepted(server.tls.ssl) == 1
                    && server.arrivedEarly == question.length, "0-RTT octets were accepted");
            claim(client.undecryptable == 0 && server.undecryptable == 0, "every packet opens");
            total += o.ns;
            if (i + 1 < rounds)
                release();
        }
        printf("%-24s %-12s %7zu %7zu %8.1f %8.1f %6zu %6zu %3zu/%-3zu %7zu %6.0f\n", k.name,
            nameOf(client.tls.writeSecrets[Level.application].suite), o.clientCost.allocs, o.serverCost.allocs,
            o.clientCost.bytes / 1024.0, o.serverCost.bytes / 1024.0, client.sent.octets, server.sent.octets,
            client.sent.datagrams, server.sent.datagrams, server.arrivedEarly, total / 1000.0 / rounds);
        if (k.groups !is null && (k.early || !k.resume))
        {
            printf("  order of the secrets (number = which call into TLS)\n");
            printSecrets(client.tls, "client");
            printSecrets(server.tls, "server");
        }
        if (!k.resume && k.groups !is null)
        {
            // What an open connection holds, and what is left without the TLS object.
            const all = Meter(0, 0, 0, o.keptClient + o.keptServer);
            const before = meter.live;
            SSL_free(client.tls.ssl);
            const clientTls = before - meter.live;
            SSL_free(server.tls.ssl);
            const serverTls = before - clientTls - meter.live;
            client.tls.ssl = server.tls.ssl = null;
            printf("  heap held while open, KiB: client %.1f, of which TLS object %.1f; server %.1f, of which %.1f\n",
                o.keptClient / 1024.0, clientTls / 1024.0, o.keptServer / 1024.0, serverTls / 1024.0);
        }
        release();
        SSL_CTX_free(ctx.client);
        SSL_CTX_free(ctx.server);
    }

    // ── replay: an attacker sends a recorded 0-RTT flight again ────────────
    {
        auto ctx = contexts(pki, "X25519");
        claim(converse(ctx, null, false).ok, "seed connection");
        release();
        auto t = ticket;
        ticket = null;

        // The recording: everything the client sends before it hears anything.
        __gshared ubyte[datagramSize][4] flight, copy;
        size_t datagrams;
        client = Endpoint.init;
        client.payload = question;
        claim(client.connect(ctx.client, "sni.test", t, true), "client opens");
        for (; datagrams < flight.length; ++datagrams)
            if (client.poll(flight[datagrams][]).length == 0)
                break;
        claim(client.payloadInEarly, "the request left in 0-RTT");
        client.close();

        printf("\nthe same 0-RTT flight delivered three times; the server reads:");
        size_t[3] read;
        foreach (i; 0 .. 3)
        {
            server = Endpoint.init;
            copy = flight; // packets are opened in place
            claim(server.accept(ctx.server, Endpoint.destinationOf(copy[0][]), true), "server opens");
            foreach (ref d; copy[0 .. datagrams])
                server.receive(d[]);
            read[i] = server.arrivedEarly;
            printf(" %zu", read[i]);
            claim(!server.failed && server.arrivedEarly + question.length * server.undecryptable == question.length,
                "early octets are read, or their packet has no keys");
            server.close();
        }
        printf(" octets\n");
        claim(read[0] == question.length, "the first delivery is accepted");
        claim((read[1] == 0 && read[2] == 0) == (qx_openssl == 1), "only OpenSSL refuses a replay by itself");

        SSL_SESSION_free(t);
        SSL_CTX_free(ctx.client);
        SSL_CTX_free(ctx.server);
    }

    // ── refusal: the server restarted, so it cannot use the ticket ──────────
    {
        auto ctx = contexts(pki, "X25519"), restarted = contexts(pki, "X25519");
        claim(converse(ctx, null, false).ok, "seed connection");
        release();
        auto t = ticket;
        ticket = null;
        auto mixed = Contexts(ctx.client, restarted.server);
        const o = converse(mixed, t, true);
        claim(o.ok && server.arrivedEarly == 0 && server.undecryptable == 1 && client.payloadInEarly == false,
            "refused octets are sent again in 1-RTT");
        printf("0-RTT refused by a restarted server: the request arrived in 1-RTT, same connection\n");
        release();
        SSL_SESSION_free(t);
        foreach (c; [ctx.client, ctx.server, restarted.client, restarted.server])
            SSL_CTX_free(c);
    }

    // ── CRYPTO data at the wrong level ──────────────────────────────────────
    {
        auto ctx = contexts(pki, "X25519");
        __gshared Tls c, s;
        c = Tls.init;
        s = Tls.init;
        immutable ubyte[3] params = [0x01, 0x01, 0x1e];
        claim(c.open(ctx.client, false, params[], 3, "sni.test") && s.open(ctx.server, true, params[], 3), "opens");
        claim(c.advance() == Progress.needInput, "ClientHello");
        // The ClientHello arrives claiming to be protected with Handshake keys.
        auto hello = c.output[Level.initial].octets[0 .. c.output[Level.initial].filled];
        const taken = s.feed(Level.handshake, hello, false) && s.advance() != Progress.failed;
        printf("ClientHello handed over as a Handshake message: %s\n",
            taken ? "accepted by the library".ptr : "refused by the library".ptr);
        claim(taken == (qx_openssl == 1), "only AWS-LC checks the level");
        c.close();
        s.close();
        SSL_CTX_free(ctx.client);
        SSL_CTX_free(ctx.server);
    }

    printf(failures == 0 ? "\nok: every claim held\n" : "\n%u claims failed\n", failures);
    return failures != 0;
}
