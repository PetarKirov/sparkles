/**
What the operating system says about a chain of certificates (TLV3 and TLV5 of
`docs/specs/tls/SPEC.md`): Security.framework on macOS, the trust manager on
Android, the chain engine and the TLS server policy of crypt32 on Windows.

This module does not use the TLS library. A call blocks, and on macOS and Windows
it may fetch a missing intermediate certificate from the network.
*/
module sparkles.tls.system_verdict;

version (Android)
    import sparkles.android.trust : askTrustManager, ChainAnswer, hasTrustManager;
else version (OSX)
    version = JudgesAnyTime;
else version (Windows)
    version = JudgesAnyTime;

/// What the operating system says about a chain of certificates.
enum TrustVerdict : ubyte
{
    trusted,          ///
    unknownAuthority, /// it leads to no authority that is trusted
    expired,          /// a certificate is not valid at this time
    wrongName,        /// it is for another name
    revoked,          /// a certificate was withdrawn
    refused,          /// for another reason
}

/// Whether the operating system judges chains itself. On Android only an app can
/// ask: a program without a Java virtual machine cannot.
package bool systemJudges() @safe nothrow @nogc
{
    version (OSX)
        return true;
    else version (Windows)
        return true;
    else version (Android)
        return hasTrustManager();
    else
        return false;
}

/// Whether it can be asked about another time than the present.
version (Android)
    package enum bool systemTakesTime = false;
else
    package enum bool systemTakesTime = true;

/// The question: who presented what, and when.
package struct ChainQuestion
{
    const(ubyte)[] certificates; /// in DER form, one after another, the peer's own first
    const(uint)[] ends;          /// where each of them ends
    const(char)[] host;          /// a DNS name or an address without brackets
    long at;                     /// in seconds since 1970
    const(ubyte)[] onlyRoot;     /// for tests: the one authority; nothing is fetched then

@safe pure nothrow @nogc:
    private size_t length() const => ends.length;

    private const(ubyte)[] opIndex(size_t i) const return scope
        => certificates[i == 0 ? 0 : ends[i - 1] .. ends[i]];
}

version (OSX)
{
    private extern (C) nothrow @nogc
    {
        alias Ref = const(void)*;
        void CFRelease(Ref);
        Ref CFDataCreate(Ref, const(ubyte)*, ptrdiff_t);
        Ref CFArrayCreate(Ref, const(Ref)*, ptrdiff_t, const(void)*);
        Ref CFArrayCreateMutable(Ref, ptrdiff_t, const(void)*);
        void CFArrayAppendValue(Ref, Ref);
        Ref CFStringCreateWithBytes(Ref, const(ubyte)*, ptrdiff_t, uint, ubyte);
        Ref CFDateCreate(Ref, double);
        ptrdiff_t CFErrorGetCode(Ref);
        extern __gshared ubyte kCFTypeArrayCallBacks;

        Ref SecCertificateCreateWithData(Ref, Ref);
        Ref SecPolicyCreateSSL(ubyte server, Ref host);
        int SecTrustCreateWithCertificates(Ref certificates, Ref policies, Ref* trust);
        int SecTrustSetAnchorCertificates(Ref trust, Ref anchors);
        int SecTrustSetVerifyDate(Ref trust, Ref date);
        int SecTrustSetNetworkFetchAllowed(Ref trust, ubyte allow);
        bool SecTrustEvaluateWithError(Ref trust, Ref* error);
    }

    // Owns one reference to an object of CoreFoundation, or null.
    private struct Owned
    {
    nothrow @nogc:
        Ref object;
        alias object this;
        @disable this(this);
        ~this()
        {
            if (object !is null)
                CFRelease(object);
        }
    }

    private Ref certificateOf(scope const(ubyte)[] der) nothrow @nogc
    {
        auto data = Owned(CFDataCreate(null, der.ptr, der.length));
        return data.object is null ? null : SecCertificateCreateWithData(null, data);
    }

    /// Asks. Anything that keeps the system from answering is a refusal.
    package TrustVerdict askSystem(in ChainQuestion question) @trusted nothrow @nogc
    {
        auto chain = Owned(CFArrayCreateMutable(null, 0, &kCFTypeArrayCallBacks));
        auto name = Owned(CFStringCreateWithBytes(null, cast(const(ubyte)*) question.host.ptr,
            question.host.length, 0x0800_0100 /* UTF-8 */, 0));
        if (question.length == 0 || chain.object is null || name.object is null)
            return TrustVerdict.refused;
        foreach (i; 0 .. question.length)
        {
            auto certificate = Owned(certificateOf(question[i]));
            if (certificate.object is null)
                return TrustVerdict.refused;
            CFArrayAppendValue(chain, certificate);
        }
        auto policy = Owned(SecPolicyCreateSSL(1, name));
        auto date = Owned(CFDateCreate(null, question.at - 978_307_200.0)); // it counts from 2001
        Owned trust;
        // Without its policy or its date it would answer another question.
        if (policy.object is null || date.object is null
            || SecTrustCreateWithCertificates(chain, policy, &trust.object) != 0
            || SecTrustSetVerifyDate(trust, date) != 0)
            return TrustVerdict.refused;
        if (question.onlyRoot.length)
        {
            auto root = Owned(certificateOf(question.onlyRoot));
            auto roots = Owned(root.object is null ? null
                : CFArrayCreate(null, &root.object, 1, &kCFTypeArrayCallBacks));
            if (roots.object is null || SecTrustSetAnchorCertificates(trust, roots) != 0
                || SecTrustSetNetworkFetchAllowed(trust, 0) != 0)
                return TrustVerdict.refused;
        }
        Owned error;
        if (SecTrustEvaluateWithError(trust, &error.object))
            return TrustVerdict.trusted;
        switch (error.object is null ? 0 : CFErrorGetCode(error))
        {
            case -67_843: // errSecNotTrusted
            case -25_318: // errSecCreateChainFailed
                return TrustVerdict.unknownAuthority;
            case -67_818: // errSecCertificateExpired
            case -67_819: // errSecCertificateNotValidYet
                return TrustVerdict.expired;
            case -67_602: // errSecHostNameMismatch
                return TrustVerdict.wrongName;
            case -67_820: // errSecCertificateRevoked
                return TrustVerdict.revoked;
            default:
                return TrustVerdict.refused;
        }
    }
}
else version (Windows)
{
    private extern (Windows) nothrow @nogc
    {
        struct CertContext;

        struct TrustStatus
        {
            uint errors, information;
        }

        struct ChainContext
        {
            uint size;
            TrustStatus status;
            // More follows, which the policy reads.
        }

        struct UsageMatch
        {
            static struct Usages // of its own, because that decides where it begins
            {
                uint count;
                const(char)** identifiers;
            }

            uint type;
            Usages usages;
        }

        struct ChainPara
        {
            uint size;
            UsageMatch usage;
        }

        struct EngineConfig
        {
            uint size;
            void* restrictedRoot, restrictedTrust, restrictedOther;
            uint additionalStores;
            void** additional;
            uint flags, urlTimeout, cacheModulus, cycleModulus;
            void* exclusiveRoot, exclusiveTrustedPeople;
            uint exclusiveFlags;
        }

        struct SslPolicy
        {
            uint size, authType, checks;
            const(wchar)* serverName;
        }

        struct PolicyPara
        {
            uint size, flags;
            void* extra;
        }

        struct PolicyStatus
        {
            uint size, error;
            int chainIndex, elementIndex;
            void* extra;
        }

        void* CertOpenStore(size_t provider, uint encoding, size_t crypt, uint flags, const(void)* para);
        int CertCloseStore(void*, uint);
        int CertAddEncodedCertificateToStore(void*, uint, const(ubyte)*, uint, uint, CertContext**);
        CertContext* CertCreateCertificateContext(uint, const(ubyte)*, uint);
        int CertFreeCertificateContext(CertContext*);
        int CertCreateCertificateChainEngine(EngineConfig*, void**);
        void CertFreeCertificateChainEngine(void*);
        int CertGetCertificateChain(void* engine, CertContext*, ulong* time, void* store, ChainPara*, uint flags,
            void*, ChainContext**);
        void CertFreeCertificateChain(ChainContext*);
        int CertVerifyCertificateChainPolicy(size_t policy, ChainContext*, PolicyPara*, PolicyStatus*);
    }

    private enum uint x509Encoding = 1;

    // A store in memory, or null.
    private void* newStore() nothrow @nogc => CertOpenStore(2 /* CERT_STORE_PROV_MEMORY */, 0, 0, 0, null);

    private bool add(void* store, scope const(ubyte)[] der) nothrow @nogc
        => CertAddEncodedCertificateToStore(store, x509Encoding, der.ptr, cast(uint) der.length,
            4 /* CERT_STORE_ADD_ALWAYS */, null) != 0;

    /// Asks. Anything that keeps the system from answering is a refusal.
    package TrustVerdict askSystem(in ChainQuestion question) @trusted nothrow @nogc
    {
        wchar[256] name = 0;
        if (question.length == 0 || question.host.length == 0 || question.host.length >= name.length)
            return TrustVerdict.refused;
        foreach (i, c; question.host)
            name[i] = c;

        auto end = CertCreateCertificateContext(x509Encoding, question[0].ptr, cast(uint) question[0].length);
        if (end is null)
            return TrustVerdict.refused;
        scope (exit) CertFreeCertificateContext(end);
        auto sent = newStore();
        if (sent is null)
            return TrustVerdict.refused;
        scope (exit) CertCloseStore(sent, 0);
        foreach (i; 1 .. question.length)
            if (!add(sent, question[i]))
                return TrustVerdict.refused;

        void* engine, roots;
        scope (exit)
        {
            if (engine !is null)
                CertFreeCertificateChainEngine(engine);
            if (roots !is null)
                CertCloseStore(roots, 0);
        }
        if (question.onlyRoot.length)
        {
            roots = newStore();
            if (roots is null || !add(roots, question.onlyRoot))
                return TrustVerdict.refused;
            EngineConfig config;
            config.size = config.sizeof;
            config.exclusiveRoot = roots;
            // Wine 11 knows the structure without its last field only.
            if (!CertCreateCertificateChainEngine(&config, &engine))
                config.size = config.exclusiveFlags.offsetof;
            if (engine is null && !CertCreateCertificateChainEngine(&config, &engine))
                return TrustVerdict.refused;
        }

        const(char)* serverAuth = "1.3.6.1.5.5.7.3.1";
        auto para = ChainPara(ChainPara.sizeof, UsageMatch(0, UsageMatch.Usages(1, &serverAuth)));
        ulong time = (question.at + 11_644_473_600) * 10_000_000; // FILETIME counts 100 ns from 1601
        ChainContext* chain;
        // It is not told to look for revoked certificates.
        if (!CertGetCertificateChain(engine, end, &time, sent, &para,
                question.onlyRoot.length ? 4 /* CERT_CHAIN_CACHE_ONLY_URL_RETRIEVAL */ : 0, null, &chain))
            return TrustVerdict.refused;
        scope (exit) CertFreeCertificateChain(chain);

        // Both checks are needed: Wine's SSL policy accepts an incomplete chain.
        const errors = chain.status.errors;
        if (errors & 0x4) // CERT_TRUST_IS_REVOKED
            return TrustVerdict.revoked;
        if (errors & (0x20 | 0x1_0000)) // CERT_TRUST_IS_UNTRUSTED_ROOT, _IS_PARTIAL_CHAIN
            return TrustVerdict.unknownAuthority;
        if (errors & 0x1) // CERT_TRUST_IS_NOT_TIME_VALID
            return TrustVerdict.expired;
        if (errors != 0)
            return TrustVerdict.refused;

        auto ssl = SslPolicy(SslPolicy.sizeof, 2 /* AUTHTYPE_SERVER */, 0, name.ptr);
        auto policy = PolicyPara(PolicyPara.sizeof, 0, &ssl);
        PolicyStatus status;
        status.size = status.sizeof;
        if (!CertVerifyCertificateChainPolicy(4 /* CERT_CHAIN_POLICY_SSL */, chain, &policy, &status))
            return TrustVerdict.refused;
        switch (status.error)
        {
            case 0:
                return TrustVerdict.trusted;
            case 0x800B_0101: // CERT_E_EXPIRED
                return TrustVerdict.expired;
            case 0x800B_0109: // CERT_E_UNTRUSTEDROOT
            case 0x800B_010A: // CERT_E_CHAINING
                return TrustVerdict.unknownAuthority;
            case 0x800B_010C: // CERT_E_REVOKED
                return TrustVerdict.revoked;
            case 0x800B_010F: // CERT_E_CN_NO_MATCH
                return TrustVerdict.wrongName;
            default:
                return TrustVerdict.refused;
        }
    }
}
else version (Android)
{
    /// Asks, about the present whatever `at` is. It does not say `wrongName`,
    /// because the trust manager does not look (TLV2). Java code runs on the
    /// caller's stack, which must not be a fiber's.
    package TrustVerdict askSystem(in ChainQuestion question) @safe nothrow @nogc
    {
        final switch (askTrustManager(question.certificates, question.ends, question.host, question.onlyRoot))
        {
            case ChainAnswer.trusted:
                return TrustVerdict.trusted;
            case ChainAnswer.unknownAuthority:
                return TrustVerdict.unknownAuthority;
            case ChainAnswer.expired:
                return TrustVerdict.expired;
            case ChainAnswer.revoked:
                return TrustVerdict.revoked;
            case ChainAnswer.refused:
                return TrustVerdict.refused;
        }
    }
}
else
{
    /// This system has no judgement of its own; nothing asks for it.
    package TrustVerdict askSystem(in ChainQuestion) @safe pure nothrow @nogc => TrustVerdict.refused;
}

version (unittest) version (JudgesAnyTime)
{
    import std.base64 : Base64;

    // A throwaway authority and a leaf for `example.test`; the keys were deleted.
    private static immutable ubyte[] authority = Base64.decode(
        "MIIBpjCCAU2gAwIBAgIUVSR7X2r1r+hD1dPmwBwg/qcek5owCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWU3BhcmtsZXMgZXhw"
        ~ "ZXJpbWVudCBDQTAeFw0yNjEyMzAyMjA1MzlaFw0zNjEyMjcyMjA1MzlaMCExHzAdBgNVBAMMFlNwYXJrbGVzIGV4cGVyaW1l"
        ~ "bnQgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATxxkUFTO99+xkwOCETRLnCZI9g9vJ0EbnAnU7XZpkEw1yBC+8Q8T3f"
        ~ "c9D6GnS044WLLF8t7xcgHd0rqjhRICCDo2MwYTAdBgNVHQ4EFgQUq8lJE4w2IZg7y4pCoSbY5Bq2oEowHwYDVR0jBBgwFoAU"
        ~ "q8lJE4w2IZg7y4pCoSbY5Bq2oEowDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAgQwCgYIKoZIzj0EAwIDRwAwRAIg"
        ~ "VASy6uQOfGC+BcTMRQvF45/CKeXGMrhccwLxB9gToX8CIFpBVTJ8CVSNBga0m3f467nclixY8yxDJl1JTvcSIouV");
    private static immutable ubyte[] leaf = Base64.decode(
        "MIIBwjCCAWigAwIBAgIUP09OKoxfGSd2H/oXdFcsIS2VxeAwCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWU3BhcmtsZXMgZXhw"
        ~ "ZXJpbWVudCBDQTAeFw0yNjEyMzAyMjA1MzlaFw0yNzAzMzAyMjA1MzlaMA8xDTALBgNVBAMMBGxlYWYwWTATBgcqhkjOPQIB"
        ~ "BggqhkjOPQMBBwNCAARFEq7VEDXgO8MN3WCgeFPdmVoGlgCN7mpNC+Rna73gvLKk0JMJK9iJZiZwOHLWbQchkEIOrOwsiYcA"
        ~ "/+IyIdUjo4GPMIGMMBcGA1UdEQQQMA6CDGV4YW1wbGUudGVzdDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNV"
        ~ "HSUEDDAKBggrBgEFBQcDATAfBgNVHSMEGDAWgBSryUkTjDYhmDvLikKhJtjkGragSjAdBgNVHQ4EFgQUl+Yh8H26hjcLwlFi"
        ~ "wwPR5e/VlvowCgYIKoZIzj0EAwIDSAAwRQIhAK8VhYMFbEHo2f38eumx+dKtftrO6mJVkUUAgIzYKUFyAiADlrV+twTxkIa8"
        ~ "Gh4lmpis2GZ7Rlbnnsg7iTic7/aXyw==");
}

/// TLV3, TLV6: the system judges the authority, the name and the time. These
/// certificates are fixed, so this runs without a TLS library.
version (JudgesAnyTime)
@("systemVerdict.fixedCertificates")
@safe unittest
{
    enum long when = 1_800_144_000; // 2027-01-15, inside both periods
    enum long year = 365 * 86_400;

    static TrustVerdict ask(scope const(ubyte)[][] chain, string host, long at, const(ubyte)[] root = authority)
    {
        const(ubyte)[] all;
        uint[] ends;
        foreach (c; chain)
        {
            all ~= c;
            ends ~= cast(uint) all.length;
        }
        return askSystem(ChainQuestion(all, ends, host, at, root));
    }

    assert(ask([leaf], "example.test", when) == TrustVerdict.trusted);
    assert(ask([leaf, authority], "example.test", when) == TrustVerdict.trusted);
    assert(ask([leaf], "other.test", when) == TrustVerdict.wrongName);
    assert(ask([leaf], "192.0.2.7", when) == TrustVerdict.wrongName);
    assert(ask([leaf], "example.test", when + year) == TrustVerdict.expired);
    assert(ask([leaf], "example.test", when - year) == TrustVerdict.expired);
    // The system's own authorities, for a chain with and without its root.
    assert(ask([leaf], "example.test", when, null) == TrustVerdict.unknownAuthority);
    assert(ask([leaf, authority], "example.test", when, null) == TrustVerdict.unknownAuthority);
    assert(ask(null, "example.test", when) == TrustVerdict.refused);
    assert(ask([leaf[0 .. $ / 2]], "example.test", when) == TrustVerdict.refused);
    assert(ask([leaf, leaf[0 .. $ / 2]], "example.test", when) == TrustVerdict.refused);
}
