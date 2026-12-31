/**
Certificates made in memory, for tests of programs that use TLS. Nothing here is
fit for real use: the keys exist to be thrown away.
*/
module sparkles.tls.testing;

import std.string : toStringz;

import sparkles.tls.c;
import sparkles.tls.config : TlsCredentials;
import sparkles.tls.engine : TlsEngine;
import sparkles.tls.trust : TlsTrust;

/// A period around the present, in seconds since 1970.
struct Validity
{
    long from, until; ///

    /// One hour either way of now.
    static Validity aroundNow() @trusted
    {
        import core.stdc.time : time;

        const now = time(null);
        return Validity(now - 3600, now + 3600);
    }
}

/// An authority that issues certificates.
final class TestAuthority
{
    private EVP_PKEY* _key;
    private X509* _certificate;
    private const(char)* _name;
    private long _serial = 1;
    private Validity _validity;

    ///
    this(string name = "Throwaway authority", Validity validity = Validity.aroundNow) @trusted
    {
        _validity = validity;
        _name = name.toStringz;
        _key = stls_new_key();
        auto what = stls_certificate(_name, null, validity.from, validity.until, _serial, 1);
        _certificate = stls_issue(&what, _key, null, null);
        assert(_key !is null && _certificate !is null);
    }

    ~this() @trusted
    {
        X509_free(_certificate);
        EVP_PKEY_free(_key);
    }

    /// The authority's own certificate.
    string pem() @trusted => pemOf(_certificate, null);

    /// ditto
    immutable(ubyte)[] der() @safe
    {
        import std.algorithm.iteration : filter;
        import std.array : join;
        import std.base64 : Base64;
        import std.string : lineSplitter, startsWith;

        return Base64.decode(pem.lineSplitter.filter!(l => !l.startsWith("-----")).join).idup;
    }

    /// Trust in this authority and no other.
    TlsTrust trust() @safe => TlsTrust.fromPem(pem).value;

    /// The PEM texts of a new certificate and its key.
    static struct Issued
    {
        string chain, key; ///

        /// ditto
        TlsCredentials credentials() const @safe => TlsCredentials.fromPem(chain, key).value;
    }

    /**
    Issues a certificate for `names`, in the form of `openssl.cnf`:
    `"DNS:example.test,IP:192.0.2.7"`; null leaves alternative names out.
    */
    Issued issue(string names, Validity validity, string commonName = "common.name.test") @trusted
    {
        auto key = stls_new_key();
        scope (exit) EVP_PKEY_free(key);
        auto what = stls_certificate(commonName.toStringz, names is null ? null : names.toStringz,
            validity.from, validity.until, ++_serial, 0);
        auto made = stls_issue(&what, key, _certificate, _key);
        assert(made !is null, names);
        scope (exit) X509_free(made);
        return Issued(pemOf(made, null), pemOf(null, key));
    }

    /// ditto
    Issued issue(string names) @safe => issue(names, _validity);
}

private string pemOf(X509* certificate, EVP_PKEY* key) @system
{
    char[8192] text;
    const n = stls_write_pem(certificate, key, text.ptr, text.length);
    assert(n != 0);
    return text[0 .. n].idup;
}

/// The highest version that a connection offers or accepts, for a test of the
/// other side: 0x0303 is TLS 1.2. Call it before the handshake.
void limitVersion(ref TlsEngine engine, ushort highest) @trusted
{
    if (highest < TLS1_2_VERSION) // OpenSSL offers no such version otherwise
        SSL_set_security_level(engine.connection, 0);
    // A floor above the ceiling would leave no version.
    const lowered = stls_set_versions(engine.connection, highest < TLS1_2_VERSION ? highest : TLS1_2_VERSION,
        highest);
    assert(lowered == 1);
}

/// Makes the TLS 1.3 connection change its keys and ask the peer to do so too, at
/// the latest with the next write.
void requestKeyUpdate(ref TlsEngine engine) @trusted
{
    assert(SSL_key_update(engine.connection, SSL_KEY_UPDATE_REQUESTED) == 1);
    assert(SSL_do_handshake(engine.connection) == 1); // OpenSSL sends it now
}

/// Asks the TLS 1.2 client for a second handshake, as an old server would.
/// AWS-LC cannot.
void renegotiate(ref TlsEngine engine) @trusted
{
    static if (!stls_is_awslc)
    {
        SSL_clear_options(engine.connection, SSL_OP_NO_RENEGOTIATION);
        assert(SSL_renegotiate(engine.connection) == 1);
        SSL_do_handshake(engine.connection);
    }
}

/// Makes the server ask for a certificate and accept any. Call it before the
/// handshake.
void askForCertificate(ref TlsEngine server) @trusted
{
    static extern (C) int accept(int, X509_STORE_CTX*) nothrow @nogc => 1;
    SSL_set_verify(server.connection, SSL_VERIFY_PEER, &accept);
}

/// The PEM text of the peer's certificate; null if it presented none.
string peerCertificate(ref TlsEngine engine) @trusted
{
    auto certificate = stls_peer_certificate(engine.connection);
    if (certificate is null)
        return null;
    scope (exit) X509_free(certificate);
    return pemOf(certificate, null);
}

/// Asks the client for a certificate after the handshake; false if TLS does not
/// allow it, because the client never said that it would answer.
bool askAfterHandshake(ref TlsEngine server) @trusted
{
    static if (stls_is_awslc)
        return false; // it has no such call
    else
    {
        scope (exit) ERR_clear_error();
        askForCertificate(server);
        return SSL_verify_client_post_handshake(server.connection) == 1;
    }
}
