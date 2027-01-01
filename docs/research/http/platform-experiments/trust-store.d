#!/usr/bin/env dub
/+ dub.sdl:
    name "http_platform_trust_store"
    targetType "executable"
    targetPath "build"
    dflags "-preview=in"
    lflags "-framework" "Security" "-framework" "CoreFoundation" platform="osx"
    libs "crypt32" platform="windows"
    // Optimised, assertions live: see docs/guidelines/AGENTS.md, build types.
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Asks the system's own verifier about a certificate chain, the way a TLS
 * library would from its verification callback, and counts the system's roots.
 *
 * macOS: `SecTrustEvaluateWithError`. Windows: `CertGetCertificateChain` and
 * `CertVerifyCertificateChainPolicy`. Linux has no verifier, only files, so
 * there it lists the bundles that exist.
 *
 * The chain is a throwaway authority and one leaf for `example.test`, embedded
 * below; their private keys were deleted. The time of verification is fixed, so
 * the certificates do not expire. The authority is trusted for the one call and
 * is never added to a store. Exits 1 if a verdict is not the expected one.
 *
 * ---
 * ci run docs/research/http/platform-experiments/trust-store.d
 * ---
 */
module http_platform_trust_store;

import core.stdc.stdio : printf;
import core.time : MonoTime;
import std.base64 : Base64;

static immutable ubyte[] authority = Base64.decode(
    "MIIBpjCCAU2gAwIBAgIUVSR7X2r1r+hD1dPmwBwg/qcek5owCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWU3BhcmtsZXMgZXhw"
    ~ "ZXJpbWVudCBDQTAeFw0yNjEyMzAyMjA1MzlaFw0zNjEyMjcyMjA1MzlaMCExHzAdBgNVBAMMFlNwYXJrbGVzIGV4cGVyaW1l"
    ~ "bnQgQ0EwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAATxxkUFTO99+xkwOCETRLnCZI9g9vJ0EbnAnU7XZpkEw1yBC+8Q8T3f"
    ~ "c9D6GnS044WLLF8t7xcgHd0rqjhRICCDo2MwYTAdBgNVHQ4EFgQUq8lJE4w2IZg7y4pCoSbY5Bq2oEowHwYDVR0jBBgwFoAU"
    ~ "q8lJE4w2IZg7y4pCoSbY5Bq2oEowDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAgQwCgYIKoZIzj0EAwIDRwAwRAIg"
    ~ "VASy6uQOfGC+BcTMRQvF45/CKeXGMrhccwLxB9gToX8CIFpBVTJ8CVSNBga0m3f467nclixY8yxDJl1JTvcSIouV");
static immutable ubyte[] leaf = Base64.decode(
    "MIIBwjCCAWigAwIBAgIUP09OKoxfGSd2H/oXdFcsIS2VxeAwCgYIKoZIzj0EAwIwITEfMB0GA1UEAwwWU3BhcmtsZXMgZXhw"
    ~ "ZXJpbWVudCBDQTAeFw0yNjEyMzAyMjA1MzlaFw0yNzAzMzAyMjA1MzlaMA8xDTALBgNVBAMMBGxlYWYwWTATBgcqhkjOPQIB"
    ~ "BggqhkjOPQMBBwNCAARFEq7VEDXgO8MN3WCgeFPdmVoGlgCN7mpNC+Rna73gvLKk0JMJK9iJZiZwOHLWbQchkEIOrOwsiYcA"
    ~ "/+IyIdUjo4GPMIGMMBcGA1UdEQQQMA6CDGV4YW1wbGUudGVzdDAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNV"
    ~ "HSUEDDAKBggrBgEFBQcDATAfBgNVHSMEGDAWgBSryUkTjDYhmDvLikKhJtjkGragSjAdBgNVHQ4EFgQUl+Yh8H26hjcLwlFi"
    ~ "wwPR5e/VlvowCgYIKoZIzj0EAwIDSAAwRQIhAK8VhYMFbEHo2f38eumx+dKtftrO6mJVkUUAgIzYKUFyAiADlrV+twTxkIa8"
    ~ "Gh4lmpis2GZ7Rlbnnsg7iTic7/aXyw==");

/// 2027-01-15 00:00 UTC, inside both validity periods.
enum long when = 1_800_144_000;

struct Verdict
{
    bool trusted;
    long code; /// the system's own error number
}

version (OSX)
{
    extern (C) nothrow @nogc
    {
        alias Ref = const(void)*;
        void CFRelease(Ref);
        Ref CFDataCreate(Ref, const(ubyte)*, ptrdiff_t);
        Ref CFArrayCreate(Ref, const(Ref)*, ptrdiff_t, const(void)*);
        ptrdiff_t CFArrayGetCount(Ref);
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
        int SecTrustCopyAnchorCertificates(Ref* anchors);
    }

    Ref certificate(scope const(ubyte)[] der)
    {
        const data = CFDataCreate(null, der.ptr, der.length);
        scope (exit) CFRelease(data);
        return SecCertificateCreateWithData(null, data);
    }

    Verdict verify(string host, bool trustAuthority)
    {
        const end = certificate(leaf), root = certificate(authority);
        const chain = CFArrayCreate(null, &end, 1, &kCFTypeArrayCallBacks);
        const roots = CFArrayCreate(null, &root, 1, &kCFTypeArrayCallBacks);
        const name = CFStringCreateWithBytes(null, cast(const(ubyte)*) host.ptr, host.length, 0x0800_0100, 0);
        const policy = SecPolicyCreateSSL(1, name);
        const date = CFDateCreate(null, when - 978_307_200.0); // CF counts from 2001
        Ref trust, error;
        scope (exit)
            foreach (r; [end, root, chain, roots, name, policy, date, trust, error])
                if (r !is null)
                    CFRelease(r);
        if (SecTrustCreateWithCertificates(chain, policy, &trust) != 0)
            return Verdict(false, -1);
        SecTrustSetVerifyDate(trust, date);
        SecTrustSetNetworkFetchAllowed(trust, 0); // this program sends nothing
        if (trustAuthority)
            SecTrustSetAnchorCertificates(trust, roots);
        const ok = SecTrustEvaluateWithError(trust, &error);
        return Verdict(ok, ok || error is null ? 0 : CFErrorGetCode(error));
    }

    void countRoots()
    {
        Ref anchors;
        const start = MonoTime.currTime;
        const rc = SecTrustCopyAnchorCertificates(&anchors);
        const ms = (MonoTime.currTime - start).total!"usecs" / 1e3;
        if (rc == 0)
        {
            printf("system roots: %td, listed in %.1f ms\n", CFArrayGetCount(anchors), ms);
            CFRelease(anchors);
        }
        printf("bundle files:\n");
        bundles(["/etc/ssl/cert.pem"]);
    }
}
else version (Windows)
{
    extern (Windows) nothrow @nogc
    {
        struct CertContext
        {
            uint encoding;
            const(ubyte)* encoded;
            uint length;
            void* info;
            void* store;
        }

        struct TrustStatus
        {
            uint errors, information;
        }

        struct ChainContext
        {
            uint size;
            TrustStatus status;
            uint chains;
            void** chain;
            uint lowerChains;
            ChainContext** lower;
            int hasRevocationFreshness;
            uint revocationFreshness;
        }

        struct Usages
        {
            uint count;
            const(char)** identifiers;
        }

        struct UsageMatch
        {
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
        void* CertOpenSystemStoreW(size_t, const(wchar)*);
        int CertCloseStore(void*, uint);
        CertContext* CertEnumCertificatesInStore(void*, CertContext*);
        int CertAddEncodedCertificateToStore(void*, uint, const(ubyte)*, uint, uint, CertContext**);
        CertContext* CertCreateCertificateContext(uint, const(ubyte)*, uint);
        int CertFreeCertificateContext(CertContext*);
        int CertCreateCertificateChainEngine(EngineConfig*, void**);
        void CertFreeCertificateChainEngine(void*);
        int CertGetCertificateChain(void* engine, CertContext*, ulong* time, void* store, ChainPara*, uint flags,
            void*, ChainContext**);
        void CertFreeCertificateChain(ChainContext*);
        int CertVerifyCertificateChainPolicy(size_t policy, ChainContext*, PolicyPara*, PolicyStatus*);
        uint GetLastError();
    }

    Verdict verify(string host, bool trustAuthority)
    {
        auto end = CertCreateCertificateContext(1, leaf.ptr, cast(uint) leaf.length);
        scope (exit) CertFreeCertificateContext(end);
        auto roots = CertOpenStore(2 /* CERT_STORE_PROV_MEMORY */, 0, 0, 0, null);
        scope (exit) CertCloseStore(roots, 0);
        CertAddEncodedCertificateToStore(roots, 1, authority.ptr, cast(uint) authority.length, 4, null);
        void* engine;
        if (trustAuthority)
        {
            EngineConfig config;
            config.size = config.sizeof;
            config.exclusiveRoot = roots;
            // Wine 11 knows the structure without its last field only.
            if (!CertCreateCertificateChainEngine(&config, &engine))
                config.size = config.exclusiveFlags.offsetof;
            if (engine is null && !CertCreateCertificateChainEngine(&config, &engine))
                return Verdict(false, GetLastError());
        }
        scope (exit)
            if (engine !is null)
                CertFreeCertificateChainEngine(engine);
        const(char)* serverAuth = "1.3.6.1.5.5.7.3.1";
        auto para = ChainPara(ChainPara.sizeof, UsageMatch(0, Usages(1, &serverAuth)));
        ulong time = (when + 11_644_473_600) * 10_000_000; // FILETIME counts 100 ns from 1601
        ChainContext* chain;
        // No revocation flag and no URL retrieval beyond the cache: this program sends nothing.
        if (!CertGetCertificateChain(engine, end, &time, null, &para, 4 /* CACHE_ONLY_URL_RETRIEVAL */, null, &chain))
            return Verdict(false, GetLastError());
        scope (exit) CertFreeCertificateChain(chain);
        // Both checks are needed, and Go makes both: Wine's SSL policy accepts an incomplete chain.
        if (chain.status.errors != 0)
            return Verdict(false, chain.status.errors);
        wchar[64] name = 0;
        foreach (i, c; host)
            name[i] = c;
        auto ssl = SslPolicy(SslPolicy.sizeof, 2 /* AUTHTYPE_SERVER */, 0, name.ptr);
        auto policy = PolicyPara(PolicyPara.sizeof, 0, &ssl);
        PolicyStatus status;
        status.size = status.sizeof;
        if (!CertVerifyCertificateChainPolicy(4 /* CERT_CHAIN_POLICY_SSL */, chain, &policy, &status))
            return Verdict(false, GetLastError());
        return Verdict(status.error == 0, status.error);
    }

    void countRoots()
    {
        auto store = CertOpenSystemStoreW(0, "ROOT"w.ptr);
        const start = MonoTime.currTime;
        int n;
        for (auto c = CertEnumCertificatesInStore(store, null); c !is null; c = CertEnumCertificatesInStore(store, c))
            ++n;
        printf("certificates in the ROOT store: %d, listed in %.1f ms\n", n,
            (MonoTime.currTime - start).total!"usecs" / 1e3);
        CertCloseStore(store, 0);
    }
}
else
{
    void countRoots()
    {
        // The list Go tries, in its order (crypto/x509/root_linux.go).
        printf("bundle files:\n");
        bundles(["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt",
            "/etc/ssl/ca-bundle.pem", "/etc/pki/tls/cacert.pem",
            "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/cert.pem"]);
    }
}

version (Posix) void bundles(scope string[] paths)
{
    import std.algorithm.searching : count;
    import std.file : exists, readText;

    foreach (path; paths)
        if (path.exists)
        {
            const text = path.readText;
            printf("  %-52.*s %3zu certificates, %zu KiB\n", cast(int) path.length, path.ptr,
                text.count("-----BEGIN CERTIFICATE"), text.length >> 10);
        }
        else
            printf("  %-52.*s absent\n", cast(int) path.length, path.ptr);
}

int main()
{
    countRoots();
    static if (is(typeof(verify("", true))))
    {
        int wrong;
        printf("\n%-34s %-9s %-14s %s\n", "case".ptr, "verdict".ptr, "system's code".ptr, "first, then again".ptr);
        foreach (c; [
            Case("trusted authority, right name", "example.test", true, true),
            Case("trusted authority, other name", "other.test", true, false),
            Case("system roots only", "example.test", false, false),
        ])
        {
            const t0 = MonoTime.currTime;
            const v = verify(c.host, c.anchored);
            const t1 = MonoTime.currTime;
            enum rounds = 50;
            foreach (_; 0 .. rounds)
                verify(c.host, c.anchored);
            const t2 = MonoTime.currTime;
            printf("%-34s %-9s %-14lld %.2f ms, %.2f ms%s\n", c.what.ptr, v.trusted ? "trusted".ptr : "refused".ptr,
                v.code, (t1 - t0).total!"usecs" / 1e3, (t2 - t1).total!"usecs" / 1e3 / rounds,
                v.trusted == c.expected ? "".ptr : "   UNEXPECTED".ptr);
            wrong += v.trusted != c.expected;
        }
        return wrong != 0;
    }
    else
    {
        printf("\nno system verifier: the TLS library verifies against one of these files\n");
        return 0;
    }
}

struct Case
{
    string what, host;
    bool anchored, expected;
}
