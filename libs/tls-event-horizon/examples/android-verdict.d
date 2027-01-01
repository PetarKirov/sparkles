#!/usr/bin/env dub
/+ dub.sdl:
    name "android_verdict"
    dependency "sparkles:android" path="../../.."
    dependency "sparkles:event-horizon" path="../../.."
    dependency "sparkles:tls" path="../../.."
    dependency "sparkles:tls-event-horizon" path="../../.."
    dependency "sparkles:wsi" path="../../.."
    targetPath "build"
    platforms "android"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
TLS in an Android app: the platform's trust manager judges the server's
certificate (`docs/specs/tls/SPEC.md`, TLV3, TLV5 and TLV6). There is no Java in
the APK, and it needs no network: the certificates are made here, and the server
is a fiber of the same program.

It is the check of what the unit tests cannot reach, because a program started
from `adb shell` has no Java virtual machine. Results go to logcat under the tag
`sparkles-tls`; the last line is `ok:` or `failed:`. Run it with
`libs/tls-event-horizon/scripts/verify-android-emulator.sh`.
*/
module android_verdict;

version (Android):

import core.lifetime : move;
import core.thread : Thread;
import core.time : MonoTime, seconds;
import std.algorithm.searching : findSplitAfter, findSplitBefore;
import std.algorithm.sorting : sort;
import std.array : array, join;
import std.base64 : Base64;
import std.conv : text;
import std.file : dirEntries, readText, SpanMode;
import std.string : lineSplitter, toStringz;

import sparkles.android.trust : askTrustManager, ChainAnswer, hasTrustManager;
import sparkles.event_horizon;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.socket : RingNet;
import sparkles.tls;
import sparkles.tls.clock : secondsNow;
import sparkles.tls.stream : acceptTls, awaitSystemTrust, connectTls, TlsConnectOptions;
import sparkles.tls.testing;
import sparkles.tls.verdict : PeerChain, systemVerdict, TrustVerdict;
import sparkles.wsi.platform.android : AndroidWsiMain;

private extern (C) int __android_log_write(int priority, const(char)* tag, const(char)* message) nothrow @nogc;

mixin AndroidWsiMain!run;

private void say(string line) nothrow
{
    __android_log_write(4, "sparkles-tls", line.toStringz);
}

private uint failures;

private void check(bool held, string what) nothrow
{
    failures += !held;
    say(text(held ? "held: " : "NOT HELD: ", what));
}

private void run()
{
    try
    {
        verdicts();
        threads();
        handshakes();
    }
    catch (Throwable e)
        check(false, e.toString);
    say(failures == 0 ? "ok: every case came out as expected" : text("failed: ", failures, " cases"));
}

private PeerName named(string host) => PeerName.parse(host).value;

/// The question alone, with an authority of our own in place of the system's.
private void verdicts()
{
    const now = secondsNow();
    auto authority = new TestAuthority;
    const root = authority.der;
    TrustVerdict ask(TestAuthority.Issued issued, string host, const(ubyte)[] trusted = root)
    {
        auto chain = presentedChain(issued.credentials);
        return systemVerdictWithRoot(chain, named(host), now, trusted);
    }

    void expect(TrustVerdict wanted, TrustVerdict got, string what)
    {
        check(wanted == got, text(what, ": ", got));
    }

    check(hasTrustManager, "an app has a trust manager");
    auto good = authority.issue("DNS:example.test,IP:192.0.2.7");
    expect(TrustVerdict.trusted, ask(good, "example.test"), "a certificate under the authority");
    expect(TrustVerdict.trusted, ask(good, "192.0.2.7"), "the same for an address");
    // Why TLV2 has the engine match the name itself.
    expect(TrustVerdict.trusted, ask(good, "other.test"), "the same for a name that it is not for");
    expect(TrustVerdict.expired, ask(authority.issue("DNS:example.test", Validity(now - 7200, now - 3600)),
        "example.test"), "an expired one");
    expect(TrustVerdict.expired, ask(authority.issue("DNS:example.test", Validity(now + 3600, now + 7200)),
        "example.test"), "one that is not valid yet");
    expect(TrustVerdict.unknownAuthority, ask(good, "example.test", (new TestAuthority("Somebody else")).der),
        "one of another authority");
    expect(TrustVerdict.refused, ask(good, "example.test", [0x30, 0x02, 0xff, 0xff]), "an authority that is noise");

    auto chain = presentedChain(good.credentials);
    expect(TrustVerdict.unknownAuthority, systemVerdict(chain, named("example.test"), now),
        "the system's own judgement of a throwaway authority");

    // A root of the system's own store, which alone is a complete chain.
    auto files = dirEntries("/system/etc/security/cacerts", SpanMode.shallow).array;
    const body_ = readText(files[0].name).findSplitAfter("-----BEGIN CERTIFICATE-----")[1]
        .findSplitBefore("-----END CERTIFICATE-----")[0];
    const der = Base64.decode(body_.lineSplitter.join);
    const uint[1] end = [cast(uint) der.length];
    check(askTrustManager(der, end[], "example.test") == ChainAnswer.trusted,
        text("a root of the system's store is trusted: ", files[0].name));

    long[21] times;
    foreach (ref t; times)
    {
        const start = MonoTime.currTime;
        cast(void) systemVerdictWithRoot(chain, named("example.test"), now, root);
        t = (MonoTime.currTime - start).total!"usecs";
    }
    times[].sort();
    say(text("one verdict: median ", times[$ / 2], " us"));
}

/// Threads that come and go: each joins the virtual machine and has to leave it,
/// or its end is the end of the process.
private void threads()
{
    auto chain = presentedChain((new TestAuthority).issue("DNS:example.test").credentials);
    __gshared uint answered;
    import core.atomic : atomicOp;

    Thread[] all;
    foreach (_; 0 .. 32)
        all ~= new Thread({
            if (systemVerdict(chain, named("example.test"), 0) == TrustVerdict.unknownAuthority)
                atomicOp!"+="(*cast(shared) &answered, 1);
        }).start();
    foreach (t; all)
        t.join();
    check(answered == 32, text("threads that asked and ended: ", answered));
}

/// The whole path: fibers, sockets, and the question on a thread of its own.
private void handshakes()
{
    auto issued = (new TestAuthority).issue("DNS:example.test");
    auto server = TlsServerConfig.create([issued.credentials]).value;

    Sched sched;
    check(!Sched.create(sched).hasError, "an event loop");
    auto ran = sched.run(() {
        auto net = RingNet(&sched);
        auto trust = awaitSystemTrust();
        check(trust.hasValue, "the system's trust");
        auto client = TlsClientConfig.create(trust.value).value;
        auto listener = move(net.listen(ipv4("127.0.0.1", 0)).value);

        auto early = connectTls(sched, move(net.connect(listener.localAddress.value).value), client,
            named("example.test"), TlsConnectOptions(at: secondsNow - 60));
        check(early.hasError && early.error.tls.kind == TlsErrorKind.configuration,
            text("another time than now: ", early.hasError ? early.error.tls.text.idup : "accepted"));
        listener.accept().value.close();

        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                auto accepted = acceptTls(sched, move(listener.accept().value), server);
                check(accepted.hasError, "the server learns that it was refused");
            });
            auto stream = connectTls(sched, move(net.connect(listener.localAddress.value).value), client,
                named("example.test"));
            check(stream.hasError && stream.error.tls.kind == TlsErrorKind.untrusted,
                "a handshake with a server that the system does not trust");
        })(sched);
    });
    check(!ran.hasError, "the loop ended well");
}
