#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_thread_scaling"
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
 * Does OpenSSL let one event loop per thread scale? Every thread runs complete
 * in-memory TLS 1.3 handshakes (client and server, no socket), and the only
 * variable is what the threads share: one `SSL_CTX` pair, a pair each, or a
 * pair each in an `OSSL_LIB_CTX` of its own (`docs/research/http/tls.md`,
 * scaling across threads).
 *
 * It asserts that every handshake succeeds, and only reports the rates: they
 * are this machine's, and moved by whatever else runs on it.
 *
 * ---
 * dub run --single thread-scaling.d -b checked
 * ---
 */
module http_tls_thread_scaling;

import core.atomic : atomicLoad, atomicStore;
import core.stdc.stdio : printf;
import core.thread : Thread;
import core.time : MonoTime, msecs;

import openssl_shim;
import tls_engine;

enum Share : ubyte
{
    context,        // every thread uses one SSL_CTX pair
    library,        // a pair per thread, one library context
    nothing,        // a pair and a library context per thread
}

final class Worker
{
    Pki* pki;
    SSL_CTX* cctx, sctx;
    OSSL_LIB_CTX* lib;
    shared bool* stop;
    ulong done;
    bool failed;
    ubyte[maxWireRecord] scratch;

    void run()
    {
        while (!atomicLoad(*stop))
        {
            Engine c, s;
            Step cs, ss;
            if (!c.open(cctx, true, Carrier.memory, "sni.test") || !s.open(sctx, false, Carrier.memory))
            {
                failed = true;
                return;
            }
            cs = c.handshake();
            carry(c, s, scratch[], () { ss = s.handshake(); });
            carry(s, c, scratch[], () { cs = c.handshake(); });
            carry(c, s, scratch[], () { ss = s.handshake(); });
            if (cs != Step.done || ss != Step.done)
            {
                failed = true;
                return;
            }
            c.close();
            s.close();
            ++done;
        }
    }
}

/// Library contexts no longer in use. They must outlive the shared `Pki`: an
/// `EVP_PKEY` caches its export into every context that used it, and freeing the
/// key after such a context crashes (seen with 4.1.0).
OSSL_LIB_CTX*[] retired;

/// Handshakes per second per thread.
double rate(ref Pki pki, uint threads, Share share)
{
    shared bool stop;
    auto workers = new Worker[threads];
    auto running = new Thread[threads];
    foreach (i, ref w; workers)
    {
        w = new Worker;
        w.pki = &pki;
        w.stop = &stop;
        if (share == Share.context && i > 0)
        {
            w.cctx = workers[0].cctx;
            w.sctx = workers[0].sctx;
        }
        else
        {
            w.lib = share == Share.nothing ? OSSL_LIB_CTX_new() : null;
            w.cctx = clientContext(pki, alpnH2Http1, w.lib);
            w.sctx = serverContext(pki, w.lib);
            // One classical group: the measurement is about locks, not ML-KEM.
            assert(tx_ctx_set_groups(w.cctx, "X25519") == 1);
        }
    }
    // The first handshake of a context fetches algorithms; keep it out.
    foreach (w; workers)
    {
        Engine c;
        assert(c.open(w.cctx, true, Carrier.memory, "sni.test"));
        cast(void) c.handshake();
        c.close();
    }

    const start = MonoTime.currTime;
    foreach (i, ref t; running)
    {
        t = new Thread(&workers[i].run);
        t.start();
    }
    Thread.sleep(400.msecs);
    atomicStore(stop, true);
    foreach (t; running)
        t.join();
    const seconds = (MonoTime.currTime - start).total!"usecs" / 1e6;

    ulong total;
    foreach (i, w; workers)
    {
        assert(!w.failed, "a handshake failed");
        total += w.done;
        if (share != Share.context || i == 0)
        {
            SSL_CTX_free(w.cctx);
            SSL_CTX_free(w.sctx);
        }
        if (w.lib !is null)
            retired ~= w.lib;
    }
    assert(total > 0);
    return total / seconds / threads;
}

int main()
{
    import core.cpuid : coresPerCPU;

    Pki pki;
    assert(Pki.create(pki, "DNS:sni.test"));
    printf("%s\nTLS 1.3 handshakes per second per thread, both ends (X25519, ECDSA P-256)\n",
        OpenSSL_version(OPENSSL_VERSION));
    printf("%8s %16s %16s %16s\n", "threads".ptr, "one SSL_CTX".ptr, "SSL_CTX each".ptr, "OSSL_LIB_CTX each".ptr);
    for (uint n = 1; n <= 16 && (n == 1 || n <= coresPerCPU); n *= 2)
        printf("%8u %16.0f %16.0f %16.0f\n", n, rate(pki, n, Share.context), rate(pki, n, Share.library),
            rate(pki, n, Share.nothing));
    pki.destroy();
    foreach (lib; retired)
        OSSL_LIB_CTX_free(lib);
    printf("ok\n");
    return 0;
}
