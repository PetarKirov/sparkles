#!/usr/bin/env dub
/+ dub.sdl:
    name "http_tls_verify_hostname"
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
 * What OpenSSL's reference-name check accepts and rejects, in complete in-memory handshakes
 * against a throwaway CA (`docs/research/http/tls.md`, certificate verification).
 *
 * Besides the expected matches it pins three traps an HTTP client must close
 * itself: an empty reference name turns the check off, a reference name with a
 * leading dot matches every subdomain, and OpenSSL before 4.1 falls back to the
 * subject's common name when the certificate has no DNS name. (AWS-LC still does,
 * but never matches a partial wildcard.)
 *
 * ---
 * dub run --single verify-hostname.d -b checked
 * ---
 */
module http_tls_verify_hostname;

import core.stdc.stdio : printf;
import core.stdc.time : time, time_t;

import openssl_shim;
import tls_engine;

@nogc nothrow:

__gshared ubyte[maxWireRecord * 2] scratch;

/// The checks a client configures.
struct Policy
{
    uint hostFlags = X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS; /// what this survey recommends
    long clockSkewSeconds; /// verify as if now were this much later
    bool trustCa = true;
}

/// OpenSSL would not take the reference name, so there was no handshake.
enum long refused = -1;

/// Handshakes for `host`; returns the verification result the client saw.
long verify(ref Pki pki, SSL_CTX* sctx, const(char)* host, in Policy policy, out bool completed, out bool alerted)
{
    auto cctx = clientContext(pki, alpnH2Http1);
    if (!policy.trustCa)
        SSL_CTX_set_cert_store(cctx, X509_STORE_new());
    Engine c, s;
    if (!c.open(cctx, true, Carrier.memory, host))
    {
        ERR_clear_error();
        c.close();
        SSL_CTX_free(cctx);
        return refused;
    }
    assert(s.open(sctx, false, Carrier.memory));
    auto param = SSL_get0_param(c.ssl);
    X509_VERIFY_PARAM_set_hostflags(param, policy.hostFlags);
    if (policy.clockSkewSeconds != 0)
        X509_VERIFY_PARAM_set_time(param, time(null) + cast(time_t) policy.clockSkewSeconds);

    Step cs = c.handshake(), ss = Step.wantInput;
    foreach (_; 0 .. 4)
    {
        carry(c, s, scratch[], () { ss = ss == Step.wantInput ? s.handshake() : ss; });
        if (cs == Step.wantInput)
            carry(s, c, scratch[], () { cs = cs == Step.wantInput ? c.handshake() : cs; });
    }
    completed = cs == Step.done && ss == Step.done;
    alerted = ss == Step.failed; // the client's alert reached the server
    const result = SSL_get_verify_result(c.ssl);
    c.close();
    s.close();
    SSL_CTX_free(cctx);
    return result;
}

__gshared uint failures;

void expect(ref Pki pki, SSL_CTX* sctx, const(char)* host, long wanted, const(char)* why, in Policy policy = Policy())
{
    bool completed, alerted;
    const got = verify(pki, sctx, host, policy, completed, alerted);
    const held = got == wanted && completed == (wanted == X509_V_OK) && alerted == (wanted != X509_V_OK && wanted != refused);
    failures += !held;
    printf("%s %-24s %-7s %-44s %s\n", held ? "  ".ptr : "!!".ptr, host[0] ? host : "(empty)".ptr,
        completed ? "accept".ptr : "reject".ptr, why,
        got == X509_V_OK ? "".ptr : got == refused ? "OpenSSL refused the name".ptr : X509_verify_cert_error_string(got));
}

int main()
{
    const v41 = tx_openssl && OpenSSL_version_num() >= 0x4010_0000;
    printf("%s\n\ncertificate: DNS example.test, *.wild.test, f*.partial.test, www.dot.test; IP 192.0.2.7, 2001:db8::7\n",
        OpenSSL_version(OPENSSL_VERSION));

    enum mismatch = X509_V_ERR_HOSTNAME_MISMATCH, ipMismatch = X509_V_ERR_IP_ADDRESS_MISMATCH;
    Pki pki;
    assert(Pki.create(pki, "DNS:example.test,DNS:*.wild.test,DNS:f*.partial.test,DNS:www.dot.test,"
        ~ "IP:192.0.2.7,IP:2001:db8::7"));
    auto sctx = serverContext(pki);

    expect(pki, sctx, "example.test", X509_V_OK, "exact name");
    expect(pki, sctx, "EXAMPLE.Test", X509_V_OK, "names compare without case");
    // 4.1 validates the syntax of a reference name before it takes it.
    expect(pki, sctx, "example.test.", v41 ? refused : mismatch, "a trailing dot is not removed");
    expect(pki, sctx, "other.test", mismatch, "another name");
    expect(pki, sctx, "cn.only.test", mismatch, "the common name, SANs present");
    expect(pki, sctx, "a.wild.test", X509_V_OK, "wildcard, one label");
    expect(pki, sctx, "a.b.wild.test", mismatch, "wildcard, two labels");
    expect(pki, sctx, "wild.test", mismatch, "wildcard, no label");
    expect(pki, sctx, "foo.partial.test", mismatch, "partial wildcard, refused by flag");
    expect(pki, sctx, "foo.partial.test", tx_openssl ? X509_V_OK : mismatch, "partial wildcard, the library's default",
        Policy(hostFlags: 0));
    expect(pki, sctx, "192.0.2.7", X509_V_OK, "IPv4 against an IP SAN");
    expect(pki, sctx, "192.0.2.8", ipMismatch, "another IPv4 address");
    expect(pki, sctx, "2001:DB8:0::7", X509_V_OK, "IPv6, another spelling");
    expect(pki, sctx, "[2001:db8::7]", v41 ? refused : mismatch, "IPv6 in URL brackets is a (wrong) name");
    printf("traps\n");
    expect(pki, sctx, "", X509_V_OK, "an empty name disables the check");
    expect(pki, sctx, ".dot.test", X509_V_OK, "a leading dot matches any subdomain");
    printf("chain and clock\n");
    expect(pki, sctx, "example.test", X509_V_ERR_UNABLE_TO_GET_ISSUER_CERT_LOCALLY, "CA not trusted",
        Policy(trustCa: false));
    expect(pki, sctx, "example.test", X509_V_ERR_CERT_HAS_EXPIRED, "verified two hours from now",
        Policy(clockSkewSeconds: 7200));
    SSL_CTX_free(sctx);
    pki.destroy();

    printf("certificate: common name cn.only.test, no SAN\n");
    Pki bare;
    assert(Pki.create(bare, null));
    sctx = serverContext(bare);
    expect(bare, sctx, "cn.only.test", v41 ? mismatch : X509_V_OK, "common name, the library's default");
    expect(bare, sctx, "cn.only.test", mismatch, "X509_CHECK_FLAG_NEVER_CHECK_SUBJECT",
        Policy(hostFlags: X509_CHECK_FLAG_NEVER_CHECK_SUBJECT));
    SSL_CTX_free(sctx);
    bare.destroy();

    printf("\n%s\n", failures == 0 ? "ok: every case came out as expected".ptr : "cases marked !! differ".ptr);
    return failures == 0 ? 0 : 1;
}
