#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_memory_handshake"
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
 * A complete TLS client and server in one thread, with no socket: libssl is
 * driven through BIOs from `@nogc nothrow` D, and every heap request it makes is
 * counted (`CRYPTO_set_mem_functions`).
 *
 * It answers five questions of `docs/research/http/tls.md`:
 *
 * $(LIST
 *   $(ITEM what a handshake allocates on each side, by version, key exchange and
 *     resumption, and how many bytes it puts on the wire)
 *   $(ITEM what an established, idle connection keeps, with and without
 *     `SSL_MODE_RELEASE_BUFFERS`)
 *   $(ITEM what one 16 KiB record costs in allocations and time, per BIO carrier)
 *   $(ITEM how deep libssl's calls go on the stack, since they run on 64 KiB fibers)
 *   $(ITEM that ALPN picks `h2`, falls back to `http/1.1`, and refuses no overlap)
 * )
 *
 * The program is written for OpenSSL; the shim also lets it build against AWS-LC,
 * which is where the comparison in `tls.md` comes from.
 *
 * Counts are exact and asserted where the design depends on them; times are
 * this machine's.
 *
 * ---
 * dub run --single memory-handshake.d -b checked
 * ---
 */
module http_tls_memory_handshake;

import core.stdc.stdio : printf;
import core.time : MonoTime;
import core.volatile : volatileLoad, volatileStore;

import alloc_meter;
import openssl_shim;
import tls_engine;

@nogc nothrow:

/// What one handshake cost.
struct Cost
{
    Meter client, server;    // heap traffic during the handshake calls
    Meter clientNew, serverNew; // heap traffic of creating the two objects
    size_t up, down;         // ciphertext bytes, client to server and back
    uint turns;              // direction changes that carried bytes
    long ns;                 // wall time, both sides, creation included
    bool ok, resumed;
}

/// The buffers a connection pair needs; static so that no stack or heap is involved.
struct Wires
{
    ubyte[maxWireRecord * 2] scratch, clientOut, serverOut;
}

__gshared Wires wires;
__gshared SSL_SESSION* savedSession;

private extern (C) int saveSession(SSL*, SSL_SESSION* s)
{
    if (savedSession !is null)
        SSL_SESSION_free(savedSession);
    savedSession = s;
    return 1; // keep the reference
}

/// Runs one handshake to the end, both sides, and lets the client read the
/// session tickets that follow it.
Cost shake(ref Engine c, ref Engine s, SSL_CTX* cctx, SSL_CTX* sctx, Carrier how, SSL_SESSION* resume = null)
{
    Cost cost;
    const start = MonoTime.currTime;
    auto m = meter;
    if (!c.open(cctx, true, how, "sni.test"))
        return cost;
    if (resume !is null)
        SSL_set_session(c.ssl, resume);
    cost.clientNew = meter.since(m);
    m = meter;
    if (!s.open(sctx, false, how))
        return cost;
    cost.serverNew = meter.since(m);
    c.lendOutput(wires.clientOut[]);
    s.lendOutput(wires.serverOut[]);

    Step cs = Step.wantInput, ss = Step.wantInput;
    void client()
    {
        const before = meter;
        if (cs != Step.done)
            cs = c.handshake();
        else
        {
            ubyte[1] none;
            size_t n;
            cast(void) c.read(none[], n); // processes NewSessionTicket
            assert(n == 0);
        }
        cost.client.add(meter.since(before));
    }
    void server()
    {
        const before = meter;
        if (ss != Step.done)
            ss = s.handshake();
        cost.server.add(meter.since(before));
    }

    client();
    for (;;)
    {
        const up = carry(c, s, wires.scratch[], &server);
        const down = carry(s, c, wires.scratch[], &client);
        cost.up += up;
        cost.down += down;
        cost.turns += (up > 0) + (down > 0);
        if (cs == Step.failed || ss == Step.failed)
            return cost;
        if (up == 0 && down == 0)
            break;
    }
    cost.ns = (MonoTime.currTime - start).total!"nsecs";
    // AWS-LC holds its tickets back until the server writes.
    if (!tx_openssl && ss == Step.done)
    {
        ubyte[1] byte_;
        size_t n;
        cast(void) s.write(byte_[], n);
        carry(s, c, wires.scratch[], () { while (c.read(byte_[], n) == Step.done) {} });
    }
    cost.ok = cs == Step.done && ss == Step.done;
    cost.resumed = SSL_session_reused(c.ssl) == 1;
    return cost;
}

/// One steady-state run: `records` times 16 KiB of plaintext, client to server.
struct Bulk
{
    size_t clientAllocs, serverAllocs;
    long ns;
    bool ok;
}

__gshared ubyte[16_384] plainOut, plainIn;

Bulk bulk(ref Engine c, ref Engine s, uint records)
{
    Bulk b;
    size_t received;
    void receive()
    {
        const before = meter.allocs;
        for (;;)
        {
            size_t n;
            const st = s.read(plainIn[], n);
            received += n;
            if (st != Step.done)
                break;
        }
        b.serverAllocs += meter.allocs - before;
    }

    const start = MonoTime.currTime;
    foreach (_; 0 .. records)
    {
        const(ubyte)[] rest = plainOut[];
        while (rest.length > 0)
        {
            const before = meter.allocs;
            size_t n;
            const st = c.write(rest, n);
            b.clientAllocs += meter.allocs - before;
            rest = rest[n .. $];
            if (st == Step.failed)
                return b;
            carry(c, s, wires.scratch[], &receive);
        }
    }
    b.ns = (MonoTime.currTime - start).total!"nsecs";
    b.ok = received == cast(size_t) records * plainOut.length;
    return b;
}

void release(ref Engine c, ref Engine s)
{
    c.close();
    s.close();
}

/// The deepest byte `work` touches below this frame, found by painting the
/// stack first. Runs on the main thread, whose stack has megabytes to spare.
pragma(inline, false)
size_t stackDepth(scope void delegate() @nogc nothrow work)
{
    enum size_t span = 512 * 1024, skip = 1024;
    enum ubyte paint = 0xA5;
    ubyte here;
    auto top = &here - skip;
    foreach (i; 0 .. span)
        volatileStore(top - i, paint);
    work();
    size_t untouched;
    foreach_reverse (i; 0 .. span)
    {
        if (volatileLoad(top - i) != paint)
            break;
        ++untouched;
    }
    return span + skip - untouched;
}

/// A claim: prints and counts when it does not hold.
__gshared uint failures;

void claim(bool holds, const(char)* what)
{
    if (holds)
        return;
    ++failures;
    printf("FAILED: %s\n", what);
}

int main()
{
    claim(installMeter(), "the allocation hook installs before OpenSSL allocates");
    printf("%s\n\n", OpenSSL_version(OPENSSL_VERSION));

    Pki pki;
    auto m = meter;
    claim(Pki.create(pki, "DNS:sni.test"), "an in-memory CA and server certificate");
    auto sctx = serverContext(pki);
    auto cctx = clientContext(pki, alpnH2Http1);
    claim(sctx !is null && cctx !is null, "contexts");
    auto setup = meter.since(m);
    printf("process set-up (library, PKI, two SSL_CTX): %zu allocations, %zu KiB kept\n\n",
        setup.allocs, setup.live / 1024);

    // Warm the per-process caches (providers fetch algorithms on first use).
    foreach (_; 0 .. 4)
    {
        Engine c, s;
        const cost = shake(c, s, cctx, sctx, Carrier.memory);
        claim(cost.ok, "warm-up handshake");
        release(c, s);
    }

    // ── handshakes ──────────────────────────────────────────────────────────
    static struct Case
    {
        const(char)* name, groups;
        int maxVersion;
        bool resume;
    }

    static immutable Case[5] cases = [
        Case("TLS 1.3, default group", null, TLS1_3_VERSION),
        Case("TLS 1.3, X25519", "X25519", TLS1_3_VERSION),
        Case("TLS 1.3, X25519, resumed", "X25519", TLS1_3_VERSION, true),
        Case("TLS 1.2, X25519", "X25519:P-256", TLS1_2_VERSION),
        Case("TLS 1.2, X25519, resumed", "X25519:P-256", TLS1_2_VERSION, true),
    ];

    printf("handshake (P-256 certificate, BIO_s_mem; allocations are per handshake)\n");
    printf("%-26s %-16s %8s %8s %8s %8s %9s %9s %6s %6s %8s\n", "case".ptr, "group".ptr,
        "new cli".ptr, "new srv".ptr, "hs cli".ptr, "hs srv".ptr, "KiB cli".ptr, "KiB srv".ptr,
        "B up".ptr, "B down".ptr, "us both".ptr);
    foreach (ref const k; cases)
    {
        auto cc = clientContext(pki, alpnH2Http1);
        auto sc = serverContext(pki);
        claim(tx_ctx_set_max_version(cc, k.maxVersion) == 1, "version");
        if (k.groups !is null)
            claim(tx_ctx_set_groups(cc, k.groups) == 1 && tx_ctx_set_groups(sc, k.groups) == 1, "groups");
        tx_ctx_set_session_cache_mode(cc, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
        SSL_CTX_sess_set_new_cb(cc, &saveSession);
        // Seed the context's own caches, and the ticket the resumed cases use.
        foreach (_; 0 .. 2)
        {
            Engine c, s;
            claim(shake(c, s, cc, sc, Carrier.memory).ok, "seed handshake");
            release(c, s);
        }

        enum rounds = 200;
        long total;
        Cost cost;
        char[32] group = 0;
        foreach (i; 0 .. rounds)
        {
            Engine c, s;
            // TLS 1.3 tickets are single-use by convention: take the newest.
            cost = shake(c, s, cc, sc, Carrier.memory, k.resume ? savedSession : null);
            claim(cost.ok && cost.resumed == k.resume, k.name);
            claim(negotiatedAlpn(c) == "h2" && negotiatedAlpn(s) == "h2", "ALPN picks h2");
            total += cost.ns;
            if (auto g = tx_group_name(c.ssl))
                foreach (j; 0 .. group.length - 1)
                    if ((group[j] = g[j]) == 0)
                        break;
            release(c, s);
        }
        printf("%-26s %-16s %8zu %8zu %8zu %8zu %9.1f %9.1f %6zu %6zu %8.0f\n", k.name, group.ptr,
            cost.clientNew.allocs, cost.serverNew.allocs, cost.client.allocs, cost.server.allocs,
            (cost.clientNew.bytes + cost.client.bytes) / 1024.0,
            (cost.serverNew.bytes + cost.server.bytes) / 1024.0,
            cost.up, cost.down, total / 1000.0 / rounds);
        SSL_CTX_free(cc);
        SSL_CTX_free(sc);
    }
    SSL_SESSION_free(savedSession);
    savedSession = null;

    // ── stack ───────────────────────────────────────────────────────────────
    {
        Engine c, s;
        size_t handshake = stackDepth(() { claim(shake(c, s, cctx, sctx, Carrier.window).ok, "handshake"); });
        size_t record = stackDepth(() { claim(bulk(c, s, 4).ok, "records"); });
        release(c, s);
        printf("\nstack below the caller: %.1f KiB for a handshake (X25519MLKEM768, ECDSA chain), %.1f KiB for records\n",
            handshake / 1024.0, record / 1024.0);
        claim(handshake < 48 * 1024, "libssl fits a 64 KiB fiber stack");
    }

    // ── resumption needs a clean end ───────────────────────────────────────
    {
        auto cc = clientContext(pki, alpnH2Http1);
        tx_ctx_set_session_cache_mode(cc, SSL_SESS_CACHE_CLIENT | SSL_SESS_CACHE_NO_INTERNAL);
        SSL_CTX_sess_set_new_cb(cc, &saveSession);
        foreach (clean; [true, false])
        {
            Engine c, s;
            claim(shake(c, s, cc, sctx, Carrier.memory).ok, "handshake that yields a ticket");
            c.close(clean);
            s.close(clean);
            Engine c2, s2;
            const again = shake(c2, s2, cc, sctx, Carrier.memory, savedSession);
            claim(again.ok && again.resumed == (clean || !tx_openssl), "only a cleanly closed connection's session resumes");
            release(c2, s2);
        }
        SSL_CTX_free(cc);
        SSL_SESSION_free(savedSession);
        savedSession = null;
        printf("\nresumption: works after a clean close, %s after SSL_free without close_notify\n",
            tx_openssl ? "refused".ptr : "and".ptr);
    }

    // ── ALPN ────────────────────────────────────────────────────────────────
    {
        auto only1 = clientContext(pki, alpnHttp1);
        auto other = clientContext(pki, alpnUnknown);
        Engine c, s;
        claim(shake(c, s, only1, sctx, Carrier.memory).ok && negotiatedAlpn(c) == "http/1.1",
            "ALPN falls back to http/1.1");
        release(c, s);
        Engine c2, s2;
        claim(!shake(c2, s2, other, sctx, Carrier.memory).ok
            && tx_err_reason(c2.lastError) == SSL_R_TLSV1_ALERT_NO_APPLICATION_PROTOCOL,
            "no ALPN overlap ends in the no_application_protocol alert");
        release(c2, s2);
        SSL_CTX_free(only1);
        SSL_CTX_free(other);
        printf("\nALPN: h2 when offered, http/1.1 when alone, no_application_protocol alert otherwise\n");
    }

    // ── what an idle connection keeps, and the steady state ─────────────────
    printf("\nestablished connection (TLS 1.3); kept = bytes both ends hold while idle\n");
    printf("%-8s %-8s %12s %12s %14s %14s %10s %10s\n", "carrier".ptr, "buffers".ptr, "kept KiB".ptr,
        "peak KiB".ptr, "allocs/rec tx".ptr, "allocs/rec rx".ptr, "us/record".ptr, "GiB/s".ptr);
    foreach (released; [false, true])
        foreach (how; [Carrier.memory, Carrier.pair, Carrier.window])
        {
            auto cc = clientContext(pki, alpnH2Http1);
            auto sc = serverContext(pki);
            if (released)
            {
                tx_ctx_set_mode(cc, SSL_MODE_RELEASE_BUFFERS);
                tx_ctx_set_mode(sc, SSL_MODE_RELEASE_BUFFERS);
            }
            {
                Engine c, s;
                claim(shake(c, s, cc, sc, how).ok, "seed handshake");
                release(c, s);
            }
            const before = meter;
            resetPeak();
            Engine c, s;
            claim(shake(c, s, cc, sc, how).ok, "handshake over every carrier");
            claim(bulk(c, s, 64).ok, "warm-up records"); // lets queues reach their size
            const kept = meter.since(before).live;
            const peak = meter.peak - before.live;
            enum records = 16_384;
            const b = bulk(c, s, records);
            claim(b.ok, "every plaintext byte arrives");
            const perTx = double(b.clientAllocs) / records;
            const perRx = double(b.serverAllocs) / records;
            printf("%-8s %-8s %12.1f %12.1f %14.3f %14.3f %10.2f %10.2f\n",
                how == Carrier.memory ? "memory".ptr : how == Carrier.pair ? "pair".ptr : "window".ptr,
                released ? "released".ptr : "kept".ptr, kept / 1024.0, peak / 1024.0, perTx, perRx,
                b.ns / 1000.0 / records, plainOut.length * double(records) / b.ns / 1.073741824);
            // Constant, whatever the record holds: 40-byte WPACKET_SUB
            // descriptors (3 per write, 1 per read), plus the record buffers
            // themselves when they are released.
            const bound = tx_openssl ? (released ? 4.01 : 3.01) : 0;
            claim(perTx <= bound && perRx <= bound, "allocations per record are bounded");
            release(c, s);
            SSL_CTX_free(cc);
            SSL_CTX_free(sc);
        }

    SSL_CTX_free(cctx);
    SSL_CTX_free(sctx);
    pki.destroy();
    printf("\n%s\n", failures == 0 ? "ok: every claim held".ptr : "some claims failed".ptr);
    return failures == 0 ? 0 : 1;
}
