/**
 * A sans-I/O TLS engine over OpenSSL: bytes in, bytes out, no descriptor.
 *
 * libssl reads ciphertext from, and writes it to, a `BIO`. Three carriers are
 * compared; the socket BIO, the only one that would make libssl perform I/O,
 * is never used:
 *
 * $(LIST
 *   $(ITEM `memory`: two `BIO_s_mem` queues, one per direction)
 *   $(ITEM `pair`: a `BIO_new_bio_pair` ring buffer per direction)
 *   $(ITEM `window`: a custom `BIO_METHOD` that reads straight from the caller's
 *     receive buffer and writes straight into the caller's send buffer)
 * )
 *
 * Shared by the programs in `docs/research/http/tls-experiments/`; the argument
 * is in `docs/research/http/tls.md`.
 */
module tls_engine;

import openssl_shim;

@nogc nothrow:

/// What carries ciphertext between libssl and the caller.
enum Carrier : ubyte
{
    memory,
    pair,
    window,
}

/// What an engine call needs next.
enum Step : ubyte
{
    done,       /// it finished
    wantInput,  /// feed more ciphertext, then call again
    wantOutput, /// drain ciphertext, then call again
    wantVerdict, /// say whether the peer's chain is trusted, then call again
    closed,     /// the peer sent `close_notify`
    truncated,  /// the transport ended without `close_notify`
    failed,     /// a protocol or verification error; see `lastError`
}

/// The largest TLS record on the wire: header, 2^14 bytes, and TLS 1.2's
/// allowance for expansion.
enum size_t maxWireRecord = 5 + (1 << 14) + 2048;

/// One end of a TLS connection. Do not move it once `open` returned: the
/// `window` carrier's BIO holds its address.
struct Engine
{
@nogc nothrow:
    SSL* ssl;
    Carrier carrier;
    ulong lastError;

    private BIO* netIn, netOut; // `memory`: the queues; `pair`: the network end, twice
    private const(ubyte)[] inbound; // `window`: ciphertext not yet consumed
    private ubyte[] room;           // `window`: the caller's send buffer
    private size_t filled;          // `window`: how much of it holds ciphertext
    private bool inboundEof;

    /// `window` only: receives the keys libssl would install in the kernel. With
    /// `SSL_OP_ENABLE_KTLS`, libssl asks its BIO, not a socket, to take over a
    /// direction. `info` is a `struct tls_crypto_info`, sequence number included.
    /// Returning true accepts, after which libssl passes plaintext.
    bool function(ref Engine e, bool transmit, const(void)* info) @nogc nothrow onKernelKeys;

    @disable this(this);

    /// Creates the connection object. `host` sets SNI and the name or address
    /// to verify; false when OpenSSL refuses it.
    bool open(SSL_CTX* ctx, bool client, Carrier how, const(char)* host = null)
    {
        ssl = SSL_new(ctx);
        if (ssl is null)
            return false;
        carrier = how;
        BIO* rd, wr;
        final switch (how)
        {
            case Carrier.memory:
                netIn = rd = BIO_new(BIO_s_mem());
                netOut = wr = BIO_new(BIO_s_mem());
                break;
            case Carrier.pair:
                if (BIO_new_bio_pair(&rd, maxWireRecord, &netIn, maxWireRecord) != 1)
                    return false;
                wr = rd;
                netOut = netIn;
                break;
            case Carrier.window:
                rd = wr = BIO_new(windowMethod());
                if (rd !is null)
                {
                    BIO_set_data(rd, &this);
                    BIO_set_init(rd, 1);
                }
                break;
        }
        if (rd is null || wr is null)
            return false;
        SSL_set_bio(ssl, rd, wr); // takes the references
        if (client)
        {
            SSL_set_connect_state(ssl);
            if (host is null)
                return true;
            // An address and a name are checked against different SANs, and
            // AWS-LC's `SSL_set1_host` does not tell them apart. SNI carries names
            // only, never an address (RFC 6066, section 3).
            auto param = SSL_get0_param(ssl);
            if (tx_is_ip(host))
                return X509_VERIFY_PARAM_set1_ip_asc(param, host) == 1;
            if (host[0] != '\0' && tx_set_sni(ssl, host) != 1)
                return false;
            return X509_VERIFY_PARAM_set1_host(param, host, 0) == 1;
        }
        SSL_set_accept_state(ssl);
        return true;
    }

    /// Frees the connection. `SSL_free` treats a connection that never sent
    /// `close_notify` as broken and marks its session not resumable
    /// (`ssl_clear_bad_session`), which silently turns off resumption; `clean`
    /// says the application saw its own end-of-message and the session is good.
    void close(bool clean = true)
    {
        if (clean)
            SSL_set_shutdown(ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN);
        if (carrier == Carrier.pair)
            BIO_free(netIn);
        SSL_free(ssl);
        ssl = null;
        netIn = netOut = null;
    }

    /// Offers received ciphertext; returns how much was taken. The `window`
    /// carrier takes the slice itself, so the buffer must outlive the calls
    /// that consume it (`pendingInput` says when they have).
    size_t feed(return scope const(ubyte)[] cipher) @trusted
    {
        if (carrier == Carrier.window)
        {
            assert(inbound.length == 0, "the previous window is not consumed yet");
            inbound = cipher;
            return cipher.length;
        }
        if (cipher.length == 0)
            return 0;
        const n = BIO_write(netIn, cipher.ptr, cast(int) cipher.length);
        return n > 0 ? n : 0;
    }

    /// Says that the transport delivered its end.
    void feedEof()
    {
        inboundEof = true;
        final switch (carrier)
        {
            case Carrier.memory: // -1 "retry" when empty becomes 0 "end of file"
                BIO_ctrl(netIn, BIO_C_SET_BUF_MEM_EOF_RETURN, 0, null);
                break;
            case Carrier.pair:
                BIO_ctrl(netIn, BIO_C_SHUTDOWN_WR, 0, null);
                break;
            case Carrier.window:
                break;
        }
    }

    /// Ciphertext of the current window that libssl has not read.
    size_t pendingInput() const @safe => inbound.length;

    /// Lends libssl the buffer it writes ciphertext into (`window` only; the
    /// other carriers own their queues). A write that finds it full returns
    /// `wantOutput`.
    void lendOutput(return scope ubyte[] buffer) @trusted
    {
        room = buffer;
        filled = 0;
    }

    /// Hands over the ciphertext produced so far: a copy into `scratch`
    /// (`memory`, `pair`), or the filled part of the lent buffer itself
    /// (`window`), which must be sent before the next call on this engine
    /// unless another buffer is lent first.
    const(ubyte)[] take(return scope ubyte[] scratch) @trusted
    {
        if (carrier == Carrier.window)
        {
            const n = filled;
            filled = 0;
            return room[0 .. n];
        }
        const n = BIO_read(netOut, scratch.ptr, cast(int) scratch.length);
        return scratch[0 .. n > 0 ? n : 0];
    }

    Step handshake() => run(() => SSL_do_handshake(ssl));

    Step read(ubyte[] plain, out size_t n)
    {
        size_t got;
        const s = run(() => SSL_read_ex(ssl, plain.ptr, plain.length, &got));
        n = got;
        return s;
    }

    Step write(in ubyte[] plain, out size_t n)
    {
        size_t put;
        const s = run(() => SSL_write_ex(ssl, plain.ptr, plain.length, &put));
        n = put;
        return s;
    }

    /// Queues `close_notify`.
    Step shutdown()
    {
        const s = run(() => SSL_shutdown(ssl) >= 0 ? 1 : -1);
        return s;
    }

    /// Every libssl call goes through here. OpenSSL's error queue is a property
    /// of the thread, not of the connection, and `SSL_get_error` consults it, so
    /// clear, call and classify are one step that nothing may interleave with.
    private Step run(scope int delegate() @nogc nothrow call)
    {
        ERR_clear_error();
        const ret = call();
        if (ret > 0)
            return Step.done;
        switch (SSL_get_error(ssl, ret))
        {
            case SSL_ERROR_WANT_READ:
                return Step.wantInput;
            case SSL_ERROR_WANT_WRITE:
                return Step.wantOutput;
            case tx_want_verdict:
                return Step.wantVerdict;
            case SSL_ERROR_ZERO_RETURN:
                return Step.closed;
            default:
                lastError = ERR_peek_last_error();
                ERR_clear_error();
                return tx_is_eof(lastError) || (lastError == 0 && inboundEof) ? Step.truncated : Step.failed;
        }
    }
}

// ── the window carrier's BIO_METHOD ─────────────────────────────────────────

private __gshared BIO_METHOD* _windowMethod;

/// Built once, on first use, from one thread.
private BIO_METHOD* windowMethod()
{
    if (_windowMethod is null)
    {
        _windowMethod = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK, "owned window");
        BIO_meth_set_write(_windowMethod, &windowWrite);
        BIO_meth_set_read(_windowMethod, &windowRead);
        BIO_meth_set_ctrl(_windowMethod, &windowCtrl);
    }
    return _windowMethod;
}

private extern (C) int windowRead(BIO* b, char* into, int n)
{
    auto e = cast(Engine*) BIO_get_data(b);
    tx_bio_clear_retry(b);
    if (e.inbound.length == 0)
    {
        if (e.inboundEof)
            return 0;
        tx_bio_set_retry_read(b);
        return -1;
    }
    const take = e.inbound.length < n ? e.inbound.length : n;
    into[0 .. take] = cast(const(char)[]) e.inbound[0 .. take];
    e.inbound = e.inbound[take .. $];
    return cast(int) take;
}

private extern (C) int windowWrite(BIO* b, const(char)* from, int n)
{
    auto e = cast(Engine*) BIO_get_data(b);
    tx_bio_clear_retry(b);
    const free = e.room.length - e.filled;
    if (free == 0)
    {
        tx_bio_set_retry_write(b);
        return -1;
    }
    const put = free < n ? free : n;
    e.room[e.filled .. e.filled + put] = cast(const(ubyte)[]) from[0 .. put];
    e.filled += put;
    return cast(int) put;
}

/// From OpenSSL's internal/bio.h: `BIO_set_ktls` is this control.
private enum BIO_CTRL_SET_KTLS = 72;

private extern (C) long windowCtrl(BIO* b, int cmd, long num, void* ptr)
{
    switch (cmd)
    {
        case BIO_CTRL_SET_KTLS:
            auto owner = cast(Engine*) BIO_get_data(b);
            return owner.onKernelKeys !is null && owner.onKernelKeys(*owner, num != 0, ptr);
        case BIO_CTRL_FLUSH:
            return 1;
        case BIO_CTRL_EOF:
            auto e = cast(Engine*) BIO_get_data(b);
            return e.inboundEof && e.inbound.length == 0;
        default:
            return 0;
    }
}

// ── contexts and a throwaway PKI ────────────────────────────────────────────

/// A CA and one server certificate it issued. Lives in memory only.
struct Pki
{
@nogc nothrow:
    EVP_PKEY* caKey, key;
    X509* ca, cert;

    static bool create(out Pki p, const(char)* san)
    {
        p.caKey = tx_gen_p256();
        p.key = tx_gen_p256();
        p.ca = tx_issue(p.caKey, "Throwaway CA", null, null, null, 1, 1);
        // The subject's common name differs from every SAN on purpose.
        p.cert = tx_issue(p.key, "cn.only.test", san, p.ca, p.caKey, 0, 2);
        return p.ca !is null && p.cert !is null;
    }

    void destroy()
    {
        X509_free(cert);
        X509_free(ca);
        EVP_PKEY_free(key);
        EVP_PKEY_free(caKey);
    }
}

/// A server context: h2 preferred over http/1.1, tickets on. `lib` selects an
/// OpenSSL library context; null is the process-wide one.
SSL_CTX* serverContext(ref Pki pki, void* lib = null)
{
    auto c = tx_ctx_new(lib, TLS_server_method());
    if (c is null || SSL_CTX_use_certificate(c, pki.cert) != 1 || SSL_CTX_use_PrivateKey(c, pki.key) != 1)
        return null;
    SSL_CTX_set_alpn_select_cb(c, &selectAlpn, null);
    configure(c);
    return c;
}

/// A client context that trusts `pki`'s CA alone and offers `alpn` (wire form).
SSL_CTX* clientContext(ref Pki pki, scope const(ubyte)[] alpn, void* lib = null)
{
    auto c = tx_ctx_new(lib, TLS_client_method());
    if (c is null || X509_STORE_add_cert(SSL_CTX_get_cert_store(c), pki.ca) != 1)
        return null;
    SSL_CTX_set_verify(c, SSL_VERIFY_PEER, null);
    if (SSL_CTX_set_alpn_protos(c, alpn.ptr, cast(uint) alpn.length) != 0) // 0 is success
        return null;
    configure(c);
    return c;
}

private void configure(SSL_CTX* c)
{
    tx_ctx_set_min_version(c, TLS1_2_VERSION);
    // A write may take part of the plaintext, and may be retried from another
    // address: both are needed when the caller's buffer moves between calls.
    tx_ctx_set_mode(c, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
    SSL_CTX_set_options(c, SSL_OP_NO_RENEGOTIATION | SSL_OP_NO_COMPRESSION);
}

/// ALPN protocol lists in wire form: length-prefixed names.
immutable ubyte[] alpnH2Http1 = cast(immutable ubyte[]) "\x02h2\x08http/1.1";
/// ditto
immutable ubyte[] alpnHttp1 = cast(immutable ubyte[]) "\x08http/1.1";
/// ditto
immutable ubyte[] alpnUnknown = cast(immutable ubyte[]) "\x05other";

private extern (C) int selectAlpn(SSL*, const(ubyte)** out_, ubyte* outLen,
    const(ubyte)* offered, uint offeredLen, void*)
{
    // The server's preference wins; no overlap is a fatal alert (RFC 7301, 3.2).
    return SSL_select_next_proto(cast(ubyte**) out_, outLen, alpnH2Http1.ptr,
        cast(uint) alpnH2Http1.length, offered, offeredLen) == OPENSSL_NPN_NEGOTIATED
        ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;
}

/// The protocol the handshake agreed on; empty when none.
const(char)[] negotiatedAlpn(ref Engine e)
{
    const(ubyte)* p;
    uint n;
    SSL_get0_alpn_selected(e.ssl, &p, &n);
    return cast(const(char)[]) p[0 .. n];
}

/// Carries everything `from` has produced to `to`, calling `consume` whenever
/// `to` holds input. Returns the bytes carried.
size_t carry(ref Engine from, ref Engine to, ubyte[] scratch, scope void delegate() @nogc nothrow consume)
{
    size_t total;
    for (;;)
    {
        auto wire = from.take(scratch);
        if (wire.length == 0)
            return total;
        total += wire.length;
        while (wire.length > 0)
        {
            const n = to.feed(wire);
            wire = wire[n .. $];
            const before = to.pendingInput;
            consume();
            if (n == 0 || (before > 0 && to.pendingInput == before))
                return total; // no progress: `to` failed, or its reader is not reading
        }
    }
}
