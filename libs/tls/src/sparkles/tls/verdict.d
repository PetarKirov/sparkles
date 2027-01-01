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

    package ChainQuestion question(return scope const(char)[] host, long at) const return scope
        => ChainQuestion(_certificates[], _ends[], host, at);
}

/**
Asks the operating system whether it trusts `chain` for `name` at the time `at`,
in seconds since 1970. It blocks, on macOS and Windows for as long as fetching a
certificate from the network takes, so keep it away from the thread of a loop; on
Android it must not be called on a fiber. Android's answer is always about the
present. On a system without a judgement of its own the answer is always `refused`.
*/
TrustVerdict systemVerdict(ref const PeerChain chain, in PeerName name, long at) @safe nothrow @nogc
    => chain.length == 0 || !name.isSet ? TrustVerdict.refused : askSystem(chain.question(name.text, at));

version (unittest)
{
    import sparkles.tls.clock : secondsNow;
    import sparkles.tls.system_verdict : systemJudges, systemTakesTime;
    import sparkles.tls.testing : presentedChain, systemVerdictWithRoot, TestAuthority, Validity;
    import sparkles.tls.trust : Decider, systemTrust;
}

/// TLV3, TLV6: the system judges the chain, the name and the time.
@("verdict.system.answers")
@safe unittest
{
    import sparkles.test_runner.skip : skipTest;

    if (!systemJudges || !systemTakesTime)
        return skipTest("this system has no judgement of its own about any time");
    else
    {
        const now = secondsNow();
        auto authority = new TestAuthority;
        const root = authority.der;
        static TrustVerdict ask(ref const PeerChain chain, string host, long at, const(ubyte)[] root)
            => systemVerdictWithRoot(chain, PeerName.parse(host).value, at, root);

        auto chain = presentedChain(
            authority.issue("DNS:example.test,DNS:*.wild.test,IP:192.0.2.7,IP:2001:db8::7").credentials);
        assert(chain.length == 1);

        foreach (host; ["example.test", "a.wild.test", "192.0.2.7", "[2001:db8::7]"])
            assert(ask(chain, host, now, root) == TrustVerdict.trusted, host);
        foreach (host; ["other.test", "a.b.wild.test", "192.0.2.8", "common.name.test"])
            assert(ask(chain, host, now, root) == TrustVerdict.wrongName, host);
        assert(ask(chain, "example.test", now + 7200, root) == TrustVerdict.expired);
        assert(ask(chain, "example.test", now - 7200, root) == TrustVerdict.expired);
        assert(ask(chain, "example.test", now, (new TestAuthority("Somebody else")).der)
            == TrustVerdict.unknownAuthority);

        auto clientsOnly = presentedChain(authority.issue("DNS:example.test", Validity.aroundNow,
            usages: "clientAuth").credentials);
        assert(ask(clientsOnly, "example.test", now, root) == TrustVerdict.refused);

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
    auto chain = presentedChain((new TestAuthority).issue("DNS:example.test").credentials);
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
