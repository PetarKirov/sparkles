/**
 * TLS 1.3 for a QUIC endpoint, over memory: CRYPTO octets in and out by
 * encryption level, secrets as they appear, no descriptor and no record layer.
 *
 * The same interface sits on OpenSSL's `SSL_set_quic_tls_cbs` (3.5 and later) and
 * on the `SSL_QUIC_METHOD` of BoringSSL and AWS-LC. Where the two differ, the
 * difference is handled and commented here.
 *
 * Shared by the programs in `docs/research/http/quic-experiments/`; the argument
 * is in `docs/research/http/quic.md`.
 */
module quic_tls;

import openssl_shim;
import packet_protection : Suite;

@nogc nothrow:

/// An encryption level. Both libraries number them this way.
enum Level : ubyte
{
    initial,
    early,
    handshake,
    application,
}

/// What `Tls.advance` reports.
enum Progress : ubyte
{
    needInput, /// more CRYPTO octets are needed
    complete,  /// the handshake is complete (not yet confirmed)
    failed,    /// see `alert`
}

/// A traffic secret, and the order in which it appeared.
struct Secret
{
    ubyte[48] octets;
    ubyte length;
    Suite suite;
    ubyte order; /// 1 for the first secret of the connection; 0 when absent
    ubyte call;  /// which `advance` delivered it

    const(ubyte)[] value() const return @nogc nothrow => octets[0 .. length];
}

/// One end of a handshake. Do not move it once `open` returned.
struct Tls
{
@nogc nothrow:
    SSL* ssl;
    bool server, complete, earlyRejected;
    ubyte alert;                /// the alert the library asked to send
    Secret[4] readSecrets, writeSecrets; /// by `Level`

    /// Outgoing CRYPTO octets per level; the endpoint takes them from `sent`.
    static struct Outgoing
    {
        ubyte[6144] octets;
        size_t filled, sent;
    }

    Outgoing[4] output;
    ubyte[256] peerParameters;
    size_t peerParametersLength;

    /// Contiguous incoming CRYPTO octets that OpenSSL has not released. AWS-LC
    /// copies instead, so there it stays empty.
    private ubyte[8192] input;
    private size_t inputEnd, inputLent, inputReleased;

    private ubyte[256] parameters; // OpenSSL keeps the pointer, not the octets
    private Level readLevel, writeLevel;
    private ubyte secretsSeen, calls;

    @disable this(this);

    /// Creates the connection object and attaches it to this struct. `session`
    /// resumes; `early` asks for (client) or permits (server) 0-RTT. The first
    /// `limits` octets of the transport parameters are the ones a client
    /// remembers with its ticket; the connection IDs come after them.
    bool open(SSL_CTX* ctx, bool isServer, scope const(ubyte)[] localParameters, size_t limits,
        const(char)* host = null, SSL_SESSION* session = null, bool early = false)
    {
        ssl = SSL_new(ctx);
        if (ssl is null)
            return false;
        server = isServer;
        // OpenSSL copies the role when the callbacks are set, so choose it first.
        if (server)
            SSL_set_accept_state(ssl);
        else
            SSL_set_connect_state(ssl);
        SSL_set_ex_data(ssl, 0, &this);
        if (host !is null && (tx_set_sni(ssl, host) != 1
            || X509_VERIFY_PARAM_set1_host(SSL_get0_param(ssl), host, 0) != 1))
            return false;
        if (session !is null && SSL_set_session(ssl, session) != 1)
            return false;
        parameters[0 .. localParameters.length] = localParameters[];

        static if (qx_openssl)
        {
            if (SSL_set_quic_tls_cbs(ssl, cast(OSSL_DISPATCH*) dispatch.ptr, null) != 1
                || SSL_set_quic_tls_transport_params(ssl, parameters.ptr, localParameters.length) != 1)
                return false;
            return !early || SSL_set_quic_tls_early_data_enabled(ssl, 1) == 1;
        }
        else
        {
            if (SSL_set_quic_method(ssl, cast(SSL_QUIC_METHOD*) &method) != 1
                || SSL_set_quic_transport_params(ssl, parameters.ptr, localParameters.length) != 1)
                return false;
            SSL_set_early_data_enabled(ssl, early);
            // Must be equal when a ticket is issued and when it is used, and cover
            // every limit the client remembers.
            return !server || !early
                || SSL_set_quic_early_data_context(ssl, parameters.ptr, limits) == 1;
        }
    }

    /// Frees the TLS object. QUIC has no `close_notify`, and OpenSSL marks the
    /// session of a connection freed without one as not resumable; `clean` says
    /// that the session is good all the same.
    void close(bool clean = true)
    {
        if (ssl !is null && clean)
            SSL_set_shutdown(ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN);
        SSL_free(ssl);
        ssl = null;
    }

    /// The level at which TLS expects the next CRYPTO octets.
    Level expects() const => readLevel;

    /// Hands over CRYPTO octets, in stream order. OpenSSL is not told the level
    /// and does not ask, so `checkLevel` is this interface's duty and not an
    /// option for a real one.
    bool feed(Level level, scope const(ubyte)[] octets, bool checkLevel = true)
    {
        static if (qx_openssl)
        {
            if (checkLevel && level != readLevel)
                return false;
            if (inputReleased == inputEnd)
                inputReleased = inputLent = inputEnd = 0;
            if (octets.length > input.length - inputEnd)
                return false; // RFC 9000, 7.5: CRYPTO_BUFFER_EXCEEDED
            input[inputEnd .. inputEnd + octets.length] = octets[];
            inputEnd += octets.length;
            return true;
        }
        else
            return SSL_provide_quic_data(ssl, cast(ssl_encryption_level_t) level, octets.ptr, octets.length) == 1;
    }

    /// Runs TLS over what was fed. Call it once at the start, for the ClientHello,
    /// and after every `feed`, also after the handshake: tickets arrive then.
    Progress advance()
    {
        ++calls;
        ERR_clear_error();
        while (!complete)
        {
            const ret = SSL_do_handshake(ssl);
            if (ret > 0)
            {
                static if (qx_openssl)
                    complete = SSL_is_init_finished(ssl) == 1;
                else if (SSL_in_early_data(ssl))
                    // The server is done as soon as it accepted 0-RTT and the client
                    // as soon as it offered it; both must call again.
                    return Progress.needInput;
                else
                    complete = true;
                if (!complete)
                    return Progress.needInput;
                break;
            }
            const why = SSL_get_error(ssl, ret);
            static if (!qx_openssl)
                if (why == SSL_ERROR_EARLY_DATA_REJECTED)
                {
                    earlyRejected = true;
                    SSL_reset_early_data_reject(ssl);
                    continue;
                }
            return why == SSL_ERROR_WANT_READ ? Progress.needInput : Progress.failed;
        }
        static if (qx_openssl)
        {
            const ret = SSL_read(ssl, null, 0);
            const why = ret > 0 ? SSL_ERROR_NONE : SSL_get_error(ssl, ret);
            return why == SSL_ERROR_NONE || why == SSL_ERROR_WANT_READ ? Progress.complete : Progress.failed;
        }
        else
            return SSL_process_quic_post_handshake(ssl) == 1 ? Progress.complete : Progress.failed;
    }

    private void addSecret(bool writing, Level level, SSL_CIPHER* cipher, scope const(ubyte)[] octets)
    {
        auto s = writing ? &writeSecrets[level] : &readSecrets[level];
        s.octets[0 .. octets.length] = octets[];
        s.length = cast(ubyte) octets.length;
        s.suite = cast(Suite)(SSL_CIPHER_get_id(cipher) & 0xffff);
        s.order = ++secretsSeen;
        s.call = calls;
        // CRYPTO frames never travel in 0-RTT packets.
        if (level == Level.early)
            return;
        (writing ? writeLevel : readLevel) = level;
    }

    private bool addOutput(Level level, scope const(ubyte)[] octets)
    {
        auto o = &output[level];
        if (octets.length > o.octets.length - o.filled)
            return false;
        o.octets[o.filled .. o.filled + octets.length] = octets[];
        o.filled += octets.length;
        return true;
    }

    private void addPeerParameters(scope const(ubyte)[] octets)
    {
        const n = octets.length < peerParameters.length ? octets.length : peerParameters.length;
        peerParameters[0 .. n] = octets[0 .. n];
        peerParametersLength = n;
    }
}

private Tls* owner(SSL* s) => cast(Tls*) SSL_get_ex_data(s, 0);

static if (qx_openssl)
{
    private extern (C)
    {
        int onSend(SSL* s, const(ubyte)* p, size_t n, size_t* consumed, void*)
        {
            auto t = owner(s);
            *consumed = n;
            return t.addOutput(t.writeLevel, p[0 .. n]);
        }

        // The library reads straight from our buffer until it releases it.
        int onReceive(SSL* s, const(ubyte)** p, size_t* n, void*)
        {
            auto t = owner(s);
            *p = t.input.ptr + t.inputLent;
            *n = t.inputEnd - t.inputLent;
            t.inputLent = t.inputEnd;
            return 1;
        }

        int onRelease(SSL* s, size_t n, void*)
        {
            owner(s).inputReleased += n;
            return 1;
        }

        int onSecret(SSL* s, uint level, int writing, const(ubyte)* p, size_t n, void*)
        {
            auto t = owner(s);
            auto cipher = level == Level.early ? qx_early_cipher(s) : SSL_get_current_cipher(s);
            if (cipher is null)
                return 0;
            // Octets left over from the old level would be read as if they had been
            // protected with the new keys (RFC 9001, 4.1.3).
            if (!writing && level != Level.early && t.inputLent != t.inputEnd)
                return 0;
            t.addSecret(writing != 0, cast(Level) level, cipher, p[0 .. n]);
            return 1;
        }

        int onParameters(SSL* s, const(ubyte)* p, size_t n, void*)
        {
            owner(s).addPeerParameters(p[0 .. n]);
            return 1;
        }

        int onAlert(SSL* s, ubyte code, void*)
        {
            owner(s).alert = code;
            return 1;
        }

        alias Callback = void function() @nogc nothrow;
    }

    private immutable OSSL_DISPATCH[7] dispatch = [
        OSSL_DISPATCH(OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_SEND, cast(Callback) &onSend),
        OSSL_DISPATCH(OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_RECV_RCD, cast(Callback) &onReceive),
        OSSL_DISPATCH(OSSL_FUNC_SSL_QUIC_TLS_CRYPTO_RELEASE_RCD, cast(Callback) &onRelease),
        OSSL_DISPATCH(OSSL_FUNC_SSL_QUIC_TLS_YIELD_SECRET, cast(Callback) &onSecret),
        OSSL_DISPATCH(OSSL_FUNC_SSL_QUIC_TLS_GOT_TRANSPORT_PARAMS, cast(Callback) &onParameters),
        OSSL_DISPATCH(OSSL_FUNC_SSL_QUIC_TLS_ALERT, cast(Callback) &onAlert),
        OSSL_DISPATCH(0, null),
    ];
}
else
{
    private extern (C)
    {
        int onReadSecret(SSL* s, ssl_encryption_level_t level, SSL_CIPHER* c, const(ubyte)* p, size_t n)
        {
            owner(s).addSecret(false, cast(Level) level, c, p[0 .. n]);
            takeParameters(s);
            return 1;
        }

        int onWriteSecret(SSL* s, ssl_encryption_level_t level, SSL_CIPHER* c, const(ubyte)* p, size_t n)
        {
            owner(s).addSecret(true, cast(Level) level, c, p[0 .. n]);
            takeParameters(s);
            return 1;
        }

        int onSend(SSL* s, ssl_encryption_level_t level, const(ubyte)* p, size_t n)
            => owner(s).addOutput(cast(Level) level, p[0 .. n]);

        int onFlush(SSL*) => 1;

        int onAlert(SSL* s, ssl_encryption_level_t, ubyte code)
        {
            owner(s).alert = code;
            return 1;
        }
    }

    // There is no callback for the peer's transport parameters; the library keeps them.
    private void takeParameters(SSL* s)
    {
        const(ubyte)* p;
        size_t n;
        SSL_get_peer_quic_transport_params(s, &p, &n);
        if (n > 0)
            owner(s).addPeerParameters(p[0 .. n]);
    }

    private immutable SSL_QUIC_METHOD method = SSL_QUIC_METHOD(
        &onReadSecret, &onWriteSecret, &onSend, &onFlush, &onAlert);
}
