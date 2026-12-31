#!/usr/bin/env dub
/+ dub.sdl:
    name "http_quic_packet_protection"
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
 * What it costs to protect one 1,200-octet QUIC packet from `@nogc nothrow` D
 * over libcrypto, and whether it allocates.
 *
 * First the code is checked against the published samples of RFC 9001, appendix
 * A: Initial keys, a client and a server Initial, the Retry integrity tag, and a
 * ChaCha20-Poly1305 short header packet. Then it measures, per suite:
 *
 * $(LIST
 *   $(ITEM sealing and opening, the AEAD alone)
 *   $(ITEM header protection, one packet at a time and sixteen at a time)
 *   $(ITEM refusing a forged packet, which an attacker can make us do)
 *   $(ITEM deriving and installing the keys of one direction)
 *   $(ITEM sealing 16 KiB at once, for contrast: the size of a TLS record)
 * )
 *
 * The program is written for OpenSSL; the shim also lets it build against AWS-LC.
 * Backs `docs/research/http/quic.md`, "Packet protection".
 */
module http_quic_packet_protection;

import core.stdc.stdio : printf;
import core.time : MonoTime;

import alloc_meter : installMeter, meter;
import openssl_shim : OPENSSL_VERSION, OpenSSL_version;
import packet_protection;

@nogc nothrow:

__gshared uint failures;

void claim(bool holds, const(char)* what)
{
    if (holds)
        return;
    ++failures;
    printf("FAILED: %s\n", what);
}

/// Hexadecimal to octets, at compile time; spaces and line ends are ignored.
template bytes(string hex)
{
    static immutable ubyte[] bytes = () {
        ubyte[] all;
        int high = -1;
        foreach (c; hex)
        {
            const d = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
            if (d < 0)
                continue;
            if (high < 0)
                high = d;
            else
            {
                all ~= cast(ubyte)(high << 4 | d);
                high = -1;
            }
        }
        return all;
    }();
}

/// The samples of RFC 9001, appendix A.
void checkSamples()
{
    ubyte[32] client, server;
    claim(initialSecrets(bytes!"8394c8f03e515708", client, server), "Initial secrets derive");
    claim(client[] == bytes!"c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea", "A.1 client secret");
    claim(server[] == bytes!"3c199828fd139efd216c155ad844cc81fb82fa8d7446fa7d78be803acdda951b", "A.1 server secret");
    Material m;
    claim(Material.derive(Suite.aes128, client[], m)
        && m.key[0 .. 16] == bytes!"1f369613dd76d5467730efcbe3b1a22d"
        && m.iv[] == bytes!"fa044b2f42a3fd3b46fb255c"
        && m.hp[0 .. 16] == bytes!"9f50449e04a0e810283a1e9933adedd2", "A.1 client key, iv, hp");

    // A.2: the client's Initial, padded to 1,200 octets.
    static immutable header = bytes!"c300000001088394c8f03e5157080000449e00000002";
    static immutable crypto = bytes!"
        060040f1010000ed0303ebf8fa56f12939b9584a3896472ec40bb863cfd3e868
        04fe3a47f06a2b69484c00000413011302010000c000000010000e00000b6578
        616d706c652e636f6dff01000100000a00080006001d00170018001000070005
        04616c706e000500050100000000003300260024001d00209370b2c9caa47fba
        baf4559fedba753de171fa71f50f1ce15d43e994ec74d748002b000302030400
        0d0010000e0403050306030203080408050806002d00020101001c0002400100
        3900320408ffffffffffffffff05048000ffff07048000ffff08011001048000
        75300901100f088394c8f03e51570806048000ffff";
    __gshared ubyte[1200] packet = 0;
    packet[] = 0;
    packet[0 .. header.length] = header[];
    packet[header.length .. header.length + crypto.length] = crypto[];
    PacketKeys seal, open;
    claim(seal.install(Suite.aes128, client[], true) && open.install(Suite.aes128, client[], false), "client keys");
    claim(seal.seal(packet[], header.length, 2) && seal.protect(packet[], 18), "A.2 seals");
    claim(packet[0 .. 32] == bytes!"c000000001088394c8f03e5157080000449e7b9aec34d1b1c98dd7689fb8ec11"
        && packet[$ - 16 .. $] == bytes!"e221af44860018ab0856972e194cd934", "A.2 matches the sample");
    claim(open.unprotect(packet[], 18) == 4 && open.open(packet[], header.length, 2)
        && packet[header.length .. header.length + crypto.length] == crypto[], "A.2 opens again");

    // A.3: the server's Initial, with a two-octet packet number.
    static immutable reply = bytes!"
        cf000000010008f067a5502a4262b5004075c0d95a482cd0991cd25b0aac406a
        5816b6394100f37a1c69797554780bb38cc5a99f5ede4cf73c3ec2493a1839b3
        dbcba3f6ea46c5b7684df3548e7ddeb9c3bf9c73cc3f3bded74b562bfb19fb84
        022f8ef4cdd93795d77d06edbb7aaf2f58891850abbdca3d20398c276456cbc4
        2158407dd074ee";
    ubyte[reply.length] r = reply[];
    claim(open.install(Suite.aes128, server[], false) && open.unprotect(r[], 18) == 2
        && r[0 .. 20] == bytes!"c1000000010008f067a5502a4262b50040750001"
        && open.open(r[], 20, 1) && r[20 .. 22] == bytes!"0200", "A.3 opens");
    r = reply[];
    r[40] ^= 1;
    claim(open.unprotect(r[], 18) == 2 && !open.open(r[], 20, 1), "a changed octet is refused");

    // A.4: the Retry integrity tag is an AEAD over nothing, with a published key.
    import openssl_shim : qx_aead_free, qx_aead_new, qx_seal;

    static immutable pseudo = bytes!"088394c8f03e515708ff000000010008f067a5502a4262b5746f6b656e";
    static immutable retryKey = bytes!"be0c690b9f66575a1d766b54e368c84e", retryNonce = bytes!"461599d35d632bf2239825bb";
    ubyte[16] tag;
    auto a = qx_aead_new(Suite.aes128, retryKey.ptr, 1);
    claim(qx_seal(a, tag.ptr, retryNonce.ptr, pseudo.ptr, pseudo.length, tag.ptr, 0) == 1
        && tag[] == bytes!"04a265ba2eff4d829058fb3f0f2496ba", "A.4 Retry tag");
    qx_aead_free(a);

    // A.5: ChaCha20-Poly1305 and the smallest packet there is.
    static immutable secret = bytes!"9ac312a7f877468ebe69422748ad00a15443f18203a07d6060f688f30f21632b";
    ubyte[21] tiny = 0;
    tiny[0 .. 5] = bytes!"4200bff401";
    ubyte[32] next;
    claim(expandLabel(Suite.chacha, secret, "quic ku", next[])
        && next[] == bytes!"1223504755036d556342ee9361d253421a826c9ecdf3c7148684b36b714881f9", "A.5 key update secret");
    claim(seal.install(Suite.chacha, secret, true) && seal.seal(tiny[], 4, 654_360_564) && seal.protect(tiny[], 1)
        && tiny[] == bytes!"4cfe4189655e5cd55c41f69080575d7999c25a5bfb", "A.5 matches the sample");
    claim(decodePacketNumber(0xa82f30ea + 1, 0x9b32, 2) == 0xa82f9b32, "RFC 9000 A.3 packet number");
    seal.release();
    open.release();
}

// ── measuring ───────────────────────────────────────────────────────────────

enum size_t packetSize = 1200, batch = 64, headerSize = 11; // short header, 8-octet ID, 2-octet number
enum size_t pnAt = 9;
__gshared ubyte[packetSize][batch] packets;
__gshared ubyte[headerSize + 16_384 + tagLength] record;

void resetHeaders()
{
    foreach (ref p; packets)
        p[0 .. headerSize] = bytes!"4100112233445566770102";
}

struct Sample
{
    double ns;     // per unit of work, in the round at the first decile
    double allocs; // per unit of work, over all rounds
}

/// Times `rounds` runs of a body that does `units` pieces of work, and reports the
/// first decile: on a shared machine the slow rounds measure the neighbours.
/// `prepare` runs before each round, outside the clock and the count.
Sample measure(size_t units, scope void delegate() @nogc nothrow prepare, scope void delegate() @nogc nothrow work)
{
    enum rounds = 2001;
    __gshared long[rounds] times;
    size_t allocs;
    foreach (i; 0 .. rounds + 50)
    {
        if (prepare !is null)
            prepare();
        const before = meter.allocs;
        const start = MonoTime.currTime;
        work();
        const spent = (MonoTime.currTime - start).total!"nsecs";
        if (i < 50)
            continue; // warm-up
        allocs += meter.allocs - before;
        times[i - 50] = spent;
    }
    // insertion sort is enough here
    foreach (i; 1 .. rounds)
    {
        const t = times[i];
        size_t j = i;
        for (; j > 0 && times[j - 1] > t; --j)
            times[j] = times[j - 1];
        times[j] = t;
    }
    return Sample(cast(double) times[rounds / 10] / units, cast(double) allocs / (cast(double) rounds * units));
}

double gib(double ns, size_t octets) => octets / ns * 1e9 / (1 << 30);

int main()
{
    claim(installMeter(), "the allocation hook installs before the library allocates");
    printf("%s\n\n", OpenSSL_version(OPENSSL_VERSION));
    checkSamples();
    printf("RFC 9001 appendix A samples: %s\n\n", failures == 0 ? "all match".ptr : "MISMATCH".ptr);

    static struct Named
    {
        const(char)* name;
        Suite suite;
    }

    static immutable Named[3] suites = [
        Named("AES-128-GCM", Suite.aes128), Named("AES-256-GCM", Suite.aes256), Named("ChaCha20-Poly1305", Suite.chacha),
    ];
    ubyte[48] secret = 0x5a;

    printf("per 1,200-octet packet, ns (first decile of 2001 rounds of 64 packets, one thread)\n");
    printf("%-18s %7s %7s %8s %9s %8s %8s %8s %7s %9s %9s\n", "suite".ptr, "seal".ptr, "open".ptr, "mask x1".ptr,
        "mask x16".ptr, "send".ptr, "receive".ptr, "forged".ptr, "allocs".ptr, "send GiB/s".ptr, "16K GiB/s".ptr);
    foreach (ref const s; suites)
    {
        PacketKeys tx, rx;
        claim(tx.install(s.suite, secret[0 .. hashLength(s.suite)], true)
            && rx.install(s.suite, secret[0 .. hashLength(s.suite)], false), "keys");
        ulong pn;
        bool ok = true;

        void sealAll()
        {
            foreach (i, ref p; packets)
                ok &= tx.seal(p[], headerSize, pn + i);
        }

        void protectAll()
        {
            foreach (ref p; packets)
                ok &= tx.protect(p[], pnAt);
        }

        const seal = measure(batch, () { resetHeaders(); }, &sealAll);
        const open = measure(batch, () { resetHeaders(); sealAll(); }, () {
            foreach (i, ref p; packets)
                ok &= rx.open(p[], headerSize, pn + i);
        });
        const mask = measure(batch, null, &protectAll);
        ubyte[16 * 16] samples, masks;
        const mask16 = measure(batch, null, () {
            foreach (g; 0 .. batch / 16)
            {
                foreach (i; 0 .. 16)
                    samples[16 * i .. 16 * i + 16] = packets[16 * g + i][pnAt + 4 .. pnAt + 20];
                ok &= tx.masks(samples[], masks[]);
                foreach (i; 0 .. 16)
                {
                    auto p = &packets[16 * g + i];
                    (*p)[0] ^= masks[16 * i] & 0x1f;
                    (*p)[pnAt] ^= masks[16 * i + 1];
                    (*p)[pnAt + 1] ^= masks[16 * i + 2];
                }
            }
        });
        const send = measure(batch, () { resetHeaders(); }, () { sealAll(); protectAll(); });
        const receive = measure(batch, () { resetHeaders(); sealAll(); protectAll(); }, () {
            foreach (i, ref p; packets)
            {
                ok &= rx.unprotect(p[], pnAt) == 2;
                ok &= rx.open(p[], headerSize, pn + i);
            }
        });
        const forged = measure(batch, () { resetHeaders(); sealAll(); protectAll(); foreach (ref p; packets) p[$ - 1] ^= 1; }, () {
            foreach (i, ref p; packets)
            {
                ok &= rx.unprotect(p[], pnAt) == 2;
                ok &= !rx.open(p[], headerSize, pn + i);
            }
        });
        const large = measure(1, null, () { ok &= tx.seal(record[], headerSize, 7); });
        claim(ok, s.name);
        const allocs = seal.allocs + open.allocs + mask.allocs + mask16.allocs + send.allocs + receive.allocs + forged.allocs;
        printf("%-18s %7.0f %7.0f %8.1f %9.1f %8.0f %8.0f %8.0f %7.2f %9.2f %9.2f\n", s.name, seal.ns, open.ns, mask.ns,
            mask16.ns, send.ns, receive.ns, forged.ns, allocs, gib(send.ns, packetSize), gib(large.ns, 16_384));
        claim(allocs == 0, "packet protection does not allocate");
        tx.release();
        rx.release();
    }

    printf("\nkeys of one direction (derive key, iv and hp; create contexts; free them)\n");
    printf("%-18s %10s %10s %12s\n", "suite".ptr, "us".ptr, "allocs".ptr, "KiB kept".ptr);
    foreach (ref const s; suites)
    {
        PacketKeys k;
        const c = measure(1, null, () {
            claim(k.install(s.suite, secret[0 .. hashLength(s.suite)], true), "install");
            k.release();
        });
        const live = meter.live;
        cast(void) k.install(s.suite, secret[0 .. hashLength(s.suite)], true);
        printf("%-18s %10.2f %10.1f %12.2f\n", s.name, c.ns / 1000, c.allocs, (meter.live - live) / 1024.0);
        k.release();
    }

    printf(failures == 0 ? "\nok: every claim held\n" : "\n%u claims failed\n", failures);
    return failures != 0;
}
