/**
Answers to a handshake that waits for the operating system's judgement (TLV5 of
`docs/specs/tls/SPEC.md`).
*/
module sparkles.tls.verdict;

import sparkles.base.buffer : HeapBuffer;
import sparkles.tls.engine : TlsEngine;
import sparkles.tls.name : PeerName;
import sparkles.tls.system_verdict : askSystem, ChainQuestion;

public import sparkles.tls.system_verdict : TrustVerdict;

/// A copy of the certificates that a peer presented, so that another thread can
/// look at them.
struct PeerChain
{
@safe nothrow @nogc:
    private HeapBuffer!ubyte _certificates; // in DER form, one after another
    private HeapBuffer!uint _ends;

    @disable this(this);

    /// Copies the chain of an engine whose handshake waits for a verdict.
    static PeerChain of(ref const TlsEngine engine)
    {
        PeerChain chain;
        foreach (i; 0 .. engine.chainLength)
        {
            const start = chain._certificates.length;
            chain._certificates.length = start + engine.copyCertificate(i, null);
            cast(void) engine.copyCertificate(i, chain._certificates[][start .. $]);
            chain._ends ~= cast(uint) chain._certificates.length;
        }
        return chain;
    }

    /// How many certificates there are.
    size_t length() const => _ends.length;

    private ChainQuestion question(return scope const(char)[] host, long at) const return scope
        => ChainQuestion(_certificates[], _ends[], host, at);
}

/**
Asks the operating system whether it trusts `chain` for `name` at the time `at`,
in seconds since 1970. It blocks, on macOS and Windows for as long as fetching a
certificate from the network takes, so keep it away from the thread of a loop. On
a system without a judgement of its own the answer is always `refused`.
*/
TrustVerdict systemVerdict(ref const PeerChain chain, in PeerName name, long at) @safe nothrow @nogc
    => chain.length == 0 || !name.isSet ? TrustVerdict.refused : askSystem(chain.question(name.text, at));

version (unittest)
{
    import core.stdc.time : time;
    import std.algorithm.mutation : move;
    import sparkles.tls.config : TlsClientConfig, TlsServerConfig;
    import sparkles.tls.engine : TlsStep;
    import sparkles.tls.system_verdict : systemJudges;
    import sparkles.tls.testing : TestAuthority, Validity;
    import sparkles.tls.trust : Decider, systemTrust, TlsTrust;

    // Lets a client that waits for a verdict meet a server with `issued`.
    private PeerChain presented(TestAuthority.Issued issued) @safe
    {
        ubyte[1 << 14] wire;
        auto trust = TlsTrust.decidedBy(Decider.system);
        auto dialled = TlsEngine.client(TlsClientConfig.create(trust).value, PeerName.parse("example.test").value);
        auto answered = TlsEngine.server(TlsServerConfig.create([issued.credentials]).value);
        auto client = move(dialled.value), server = move(answered.value);
        foreach (_; 0 .. 8)
        {
            if (client.handshake() == TlsStep.wantVerdict)
                return PeerChain.of(client);
            assert(server.feed(wire[0 .. client.drain(wire[])]) >= 0);
            cast(void) server.handshake();
            cast(void) client.feed(wire[0 .. server.drain(wire[])]);
        }
        assert(false, "no verdict was asked for");
    }

    private TrustVerdict ask(ref const PeerChain chain, string host, long at, const(ubyte)[] root = null) @safe
    {
        const name = PeerName.parse(host).value;
        auto question = chain.question(name.text, at);
        question.onlyRoot = root;
        return askSystem(question);
    }
}

/// TLV3, TLV6: the system judges the chain, the name and the time.
@("verdict.system.answers")
@safe unittest
{
    import sparkles.test_runner.skip : skipTest;

    static if (!systemJudges)
        return skipTest("this system has no judgement of its own");
    else
    {
        const now = (() @trusted => cast(long) time(null))();
        auto authority = new TestAuthority;
        const root = authority.der;
        auto chain = presented(authority.issue("DNS:example.test,DNS:*.wild.test,IP:192.0.2.7,IP:2001:db8::7"));
        assert(chain.length == 1);

        foreach (host; ["example.test", "a.wild.test", "192.0.2.7", "[2001:db8::7]"])
            assert(ask(chain, host, now, root) == TrustVerdict.trusted, host);
        foreach (host; ["other.test", "a.b.wild.test", "192.0.2.8", "common.name.test"])
            assert(ask(chain, host, now, root) == TrustVerdict.wrongName, host);
        assert(ask(chain, "example.test", now + 7200, root) == TrustVerdict.expired);
        assert(ask(chain, "example.test", now - 7200, root) == TrustVerdict.expired);
        assert(ask(chain, "example.test", now, (new TestAuthority("Somebody else")).der)
            == TrustVerdict.unknownAuthority);

        // The public way: nobody trusts an authority that a test made.
        assert(systemVerdict(chain, PeerName.parse("example.test").value, now) == TrustVerdict.unknownAuthority);
    }
}

/// Without a chain or a name, or with a certificate that is none, nobody is
/// trusted.
@("verdict.system.nothingToAsk")
@safe unittest
{
    PeerChain none;
    assert(systemVerdict(none, PeerName.parse("example.test").value, 0) == TrustVerdict.refused);
    auto chain = presented((new TestAuthority).issue("DNS:example.test"));
    assert(systemVerdict(chain, PeerName.init, 0) == TrustVerdict.refused);

    static immutable ubyte[4] noise = [0x30, 0x02, 0xff, 0xff];
    static immutable uint[1] ends = [4];
    assert(askSystem(ChainQuestion(noise[], ends[], "example.test", 0)) == TrustVerdict.refused);
}

/// TLV3: where the system judges, its trust makes a handshake ask for a verdict.
@("verdict.systemTrust")
@safe unittest
{
    import sparkles.test_runner.skip : skipTest;

    auto trust = systemTrust();
    if (trust.hasError)
        return skipTest("this machine names no trusted authorities");
    assert((trust.value.decider == Decider.system) == systemJudges);
}
