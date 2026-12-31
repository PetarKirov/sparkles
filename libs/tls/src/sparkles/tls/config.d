/**
What connections have in common: trust, credentials and application protocols
(section 4 of `docs/specs/tls/SPEC.md`). A configuration does not change once it
is created; copies share it, also across threads.
*/
module sparkles.tls.config;

import core.atomic : atomicOp;
import core.memory : pureFree, pureMalloc;

import sparkles.tls.c;
import sparkles.tls.engine : chooseIdentity, chooseProtocol, decideForSystem, keepKeyLine, keepSession;
import sparkles.tls.errors : TlsErrorKind, TlsResult, tlsErr, tlsOk;
import sparkles.tls.handle : Handle;
import sparkles.tls.trust : Decider, TlsTrust;

@safe nothrow @nogc:

package struct CredentialsBody
{
    X509* leaf;
    EVP_PKEY* key;
    typeof(stls_read_chain_rest()) rest;

    void release() @system nothrow @nogc
    {
        X509_free(leaf);
        EVP_PKEY_free(key);
        stls_free_chain(rest);
    }
}

// The type of a stack of certificates, which has no name D could spell.
private auto stls_read_chain_rest() @system
{
    import std.traits : Parameters, PointerTarget;

    return PointerTarget!(Parameters!stls_read_chain[2]).init;
}

/// A certificate chain and the key of its first certificate.
struct TlsCredentials
{
    package Handle!CredentialsBody handle;

@safe nothrow @nogc:
    ///
    bool isSet() const pure => handle.isSet;

    /**
    Reads a chain, the certificate of this side first, and its private key, both
    in PEM. A key that is encrypted, or that does not match the certificate,
    fails here and not at the first handshake.
    */
    static TlsResult!TlsCredentials fromPem(scope const(char)[] chain, scope const(char)[] key) @trusted
    {
        scope (exit) ERR_clear_error();
        TlsCredentials made;
        made.handle = Handle!CredentialsBody.create();
        if (!made.isSet)
            return tlsErr!TlsCredentials(TlsErrorKind.outOfMemory, "no memory for credentials");
        auto b = made.handle.get;
        if (chain.length <= int.max)
            b.leaf = stls_read_chain(chain.ptr, chain.length, &b.rest);
        if (b.leaf is null)
            return tlsErr!TlsCredentials(TlsErrorKind.configuration, "the certificate chain cannot be read");
        if (key.length <= int.max)
            b.key = stls_read_key(key.ptr, key.length);
        if (b.key is null)
            return tlsErr!TlsCredentials(TlsErrorKind.configuration, "the private key cannot be read");
        if (X509_check_private_key(b.leaf, b.key) != 1)
            return tlsErr!TlsCredentials(TlsErrorKind.configuration,
                "the private key does not belong to the certificate");
        return tlsOk(made);
    }
}

package struct ConfigBody
{
    ulong id; // never used twice in a process
    SSL_CTX* context;
    TlsTrust trust;
    TlsCredentials credentials;
    bool keyLog;
    ubyte protocolBytes;
    ubyte[255] protocols; // as they go on the wire: each with its length in front
    Identity[] identities; // a server's, on the C heap

    static struct Identity
    {
        TlsCredentials credentials;
        SSL_CTX* context;
    }

    const(ubyte)[] offered() const return @safe pure nothrow @nogc => protocols[0 .. protocolBytes];

    void release() @system nothrow @nogc
    {
        foreach (ref identity; identities)
        {
            SSL_CTX_free(identity.context);
            destroy!false(identity);
        }
        pureFree(identities.ptr);
        SSL_CTX_free(context);
        destroy!false(trust);
        destroy!false(credentials);
    }

    /// Takes the names of protocols; false if one is empty or all are too long.
    bool setProtocols(scope const(char[])[] names) @safe pure nothrow @nogc
    {
        size_t at;
        foreach (name; names)
        {
            if (name.length == 0 || at + 1 + name.length > protocols.length)
                return false;
            protocols[at++] = cast(ubyte) name.length;
            foreach (c; name)
                protocols[at++] = c;
        }
        protocolBytes = cast(ubyte) at;
        return true;
    }
}

private shared ulong lastId;

private TlsResult!T refused(T)(string why) => tlsErr!T(TlsErrorKind.configuration, why);

private Handle!ConfigBody newBody() @trusted
{
    auto handle = Handle!ConfigBody.create();
    if (handle.isSet)
        handle.get.id = lastId.atomicOp!"+="(1);
    return handle;
}

/// What the client side of connections has in common.
struct TlsClientConfig
{
    package Handle!ConfigBody handle;

@safe nothrow @nogc:
    ///
    bool isSet() const pure => handle.isSet;

    /**
    Params:
        trust = whose certificates are accepted
        protocols = the application protocols to offer, the preferred one first
        credentials = what to present when a server asks for a certificate
        keyLog = keep the session's secrets for `takeKeyLog`, to decrypt a
            recording with; no environment variable does this
    */
    static TlsResult!TlsClientConfig create(TlsTrust trust, scope const(char[])[] protocols = null,
        TlsCredentials credentials = TlsCredentials.init, bool keyLog = false) @trusted
    {
        scope (exit) ERR_clear_error();
        if (!trust.isSet)
            return refused!TlsClientConfig("a client needs a trust");
        TlsClientConfig made;
        made.handle = newBody();
        if (!made.isSet)
            return tlsErr!TlsClientConfig(TlsErrorKind.outOfMemory, "no memory for a configuration");
        auto b = made.handle.get;
        b.trust = trust;
        b.credentials = credentials;
        b.keyLog = keyLog;
        if (!b.setProtocols(protocols))
            return refused!TlsClientConfig("an application protocol is empty, or the list too long");
        b.context = stls_ctx_new(1);
        if (b.context is null)
            return tlsErr!TlsClientConfig(TlsErrorKind.outOfMemory, "no memory for a TLS context");
        final switch (trust.handle.get.decider)
        {
            case Decider.library:
                SSL_CTX_set1_cert_store(b.context, trust.handle.get.store);
                SSL_CTX_set_verify(b.context, SSL_VERIFY_PEER, null);
                break;
            case Decider.system:
                stls_ctx_set_decider(b.context, &decideForSystem);
                break;
            case Decider.nobody:
                SSL_CTX_set_verify(b.context, SSL_VERIFY_NONE, null);
                break;
        }
        // This one returns 0 for success.
        if (b.protocolBytes && SSL_CTX_set_alpn_protos(b.context, b.protocols.ptr, b.protocolBytes) != 0)
            return refused!TlsClientConfig("the TLS library refused the application protocols");
        if (credentials.isSet && !useCredentials(b.context, credentials))
            return refused!TlsClientConfig("the TLS library refused the client's certificate");
        stls_ctx_on_session(b.context, &keepSession);
        if (keyLog)
            SSL_CTX_set_keylog_callback(b.context, &keepKeyLine);
        return tlsOk(made);
    }

    /**
    $(B Accepts whatever certificate the peer presents, for whatever name.) The
    connection is encrypted, but anybody on the way can read and change it. It
    reports `certificateUnchecked`.
    */
    static TlsResult!TlsClientConfig dangerouslyAcceptAnyCertificate(
        scope const(char[])[] protocols = null, TlsCredentials credentials = TlsCredentials.init,
        bool keyLog = false)
    {
        auto nobody = TlsTrust.decidedBy(Decider.nobody);
        if (!nobody.isSet)
            return tlsErr!TlsClientConfig(TlsErrorKind.outOfMemory, "no memory for a trust");
        return create(nobody, protocols, credentials, keyLog);
    }

    /// Tells configurations apart, also after one was dropped: a session of one
    /// is never offered under another.
    ulong identity() const pure scope => handle.get.id;
}

/// What the server side of connections has in common.
struct TlsServerConfig
{
    package Handle!ConfigBody handle;

@safe nothrow @nogc:
    ///
    bool isSet() const pure => handle.isSet;

    /**
    Params:
        credentials = the identities of the server; a client gets the first one
            whose certificate is for the name it asks for, otherwise the first
        protocols = the application protocols to accept, the preferred one first
        keyLog = as for a client
    */
    static TlsResult!TlsServerConfig create(scope TlsCredentials[] credentials,
        scope const(char[])[] protocols = null, bool keyLog = false) @trusted
    {
        scope (exit) ERR_clear_error();
        if (credentials.length == 0)
            return refused!TlsServerConfig("a server needs a certificate");
        TlsServerConfig made;
        made.handle = newBody();
        if (!made.isSet)
            return tlsErr!TlsServerConfig(TlsErrorKind.outOfMemory, "no memory for a configuration");
        auto b = made.handle.get;
        b.keyLog = keyLog;
        if (!b.setProtocols(protocols))
            return refused!TlsServerConfig("an application protocol is empty, or the list too long");
        alias Identity = ConfigBody.Identity;
        auto memory = cast(Identity*) pureMalloc(credentials.length * Identity.sizeof);
        if (memory is null)
            return tlsErr!TlsServerConfig(TlsErrorKind.outOfMemory, "no memory for a configuration");
        b.identities = memory[0 .. 0];
        foreach (ref one; credentials)
        {
            if (!one.isSet)
                return refused!TlsServerConfig("credentials that nothing was read into");
            import core.lifetime : emplace;

            auto identity = memory + b.identities.length;
            emplace(identity, one, stls_ctx_new(0));
            b.identities = memory[0 .. b.identities.length + 1];
            if (identity.context is null)
                return tlsErr!TlsServerConfig(TlsErrorKind.outOfMemory, "no memory for a TLS context");
            if (!useCredentials(identity.context, one))
                return refused!TlsServerConfig("the TLS library refused the server's certificate");
            if (b.protocolBytes)
                SSL_CTX_set_alpn_select_cb(identity.context, &chooseProtocol, null);
            if (keyLog)
                SSL_CTX_set_keylog_callback(identity.context, &keepKeyLine);
        }
        if (b.identities.length > 1)
            stls_ctx_on_server_name(b.identities[0].context, &chooseIdentity, null);
        return tlsOk(made);
    }
}

private bool useCredentials(SSL_CTX* context, ref TlsCredentials credentials) @system
{
    auto c = credentials.handle.get;
    return stls_ctx_set_chain(context, c.leaf, c.key, c.rest) == 1;
}
