/**
One end of a TLS connection as an engine that takes bytes and returns bytes
(section 2 of `docs/specs/tls/SPEC.md`). It never touches a socket, never waits
and never calls back into the program.

Every operation returns a $(LREF TlsStep) that says how to go on. After each one
the caller takes what the engine has to send with `drain`, also when the step
was `done`.
*/
module sparkles.tls.engine;

import core.memory : pureFree, pureMalloc;
import core.stdc.config : c_long, c_ulong;
import core.stdc.string : memcpy, memmove, strlen;

import sparkles.tls.c;
import sparkles.tls.clock : secondsNow;
import sparkles.tls.config : ConfigBody, TlsClientConfig, TlsServerConfig;
import sparkles.tls.errors : TlsError, TlsErrorKind, TlsResult, tlsErr, tlsOk;
import sparkles.tls.handle : Handle;
import sparkles.tls.name : PeerName;
import sparkles.tls.sessions : TlsSession, TlsSessionKey;
import sparkles.tls.system_verdict : systemTakesTime, TrustVerdict;
import sparkles.tls.trust : Decider;

/// How an operation goes on.
enum TlsStep : ubyte
{
    done,        /// it has finished
    wantInput,   /// repeat it when received bytes have been fed
    wantOutput,  /// repeat it when bytes have been drained
    wantVerdict, /// say whether the peer's certificates are trusted, then repeat it
    closed,      /// this direction ended in order: the peer said so, or this side did
    truncated,   /// the transport ended and the peer never said that it was finished
    failed,      /// the connection is over; `error` says why
}

/// The greatest number of bytes that one TLS record can hold.
enum size_t tlsRecordContent = 1 << 14;

// A record on the wire: its header, the content, and the most that TLS 1.2 lets
// a cipher add.
private enum size_t recordGrowth = 5 + 2048;
// Room for what may leave with a record: the answer to a key update, an alert.
private enum size_t reserved = 256;
private enum size_t alertRoom = 128;
private enum size_t inputRoom = tlsRecordContent + recordGrowth;
private enum size_t outputRoom = tlsRecordContent + recordGrowth + reserved;
private enum size_t keyLogRoom = 1024;

/// The alerts that this layer chooses or reads.
private enum Alert : short
{
    closeNotify = 0,
    badCertificate = 42,
    certificateRevoked = 44,
    certificateExpired = 45,
    certificateUnknown = 46,
    unknownAuthority = 48,
    noApplicationProtocol = 120,
}

/// The state behind a `TlsEngine`. The TLS library holds its address.
private struct EngineBody
{
    SSL* ssl;
    Handle!ConfigBody config; // outlives `ssl`, whose callbacks use it
    PeerName name;

    ubyte* input, output;
    size_t inputStart, inputEnd, outputStart, outputEnd;
    char* keyLog;
    size_t keyLogLength;

    bool isClient, established, transportEnded, closing, isOver;
    bool receiving, sending; // the transport works on a part of `input`, of `output`
    bool hasVerdict;
    TrustVerdict verdict;
    TlsErrorKind refusal; // why this side refused the peer, if it did
    short alertSent = -1, alertReceived = -1;
    TlsError error;

    SSL_SESSION*[4] sessions; // received and not yet taken
    ubyte sessionCount;

nothrow @nogc:

    size_t waitingOutput() const @safe pure => outputEnd - outputStart;

    /// The room for more output. What is being sent stays where it is.
    size_t outputLeft() const @safe pure => outputRoom - (sending ? outputEnd : waitingOutput);

    /// The one place that calls the TLS library to make progress (TLE2). Its
    /// queue of errors belongs to the thread, so that clearing it, the call and
    /// reading the result must not be separated.
    TlsStep run(scope int delegate() nothrow @nogc call)
    {
        ERR_clear_error();
        const ret = call();
        if (ret > 0)
            return TlsStep.done;
        const code = SSL_get_error(ssl, ret);
        switch (code)
        {
            case SSL_ERROR_WANT_READ:
                // The library is not told about the end of the transport: it
                // would call it an error of the connection, and refuse to write.
                return transportEnded && inputStart == inputEnd ? TlsStep.truncated : TlsStep.wantInput;
            case SSL_ERROR_WANT_WRITE:
                return TlsStep.wantOutput;
            case SSL_ERROR_ZERO_RETURN:
                return TlsStep.closed;
            case stls_want_verdict:
                return TlsStep.wantVerdict;
            default:
                return fail(ERR_peek_last_error());
        }
    }

    TlsStep fail(c_ulong code)
    {
        const reason = stls_error_reason(code);
        const ofTls = stls_error_library(code) == ERR_LIB_SSL;
        enum alertReasons = SSL_AD_REASON_OFFSET;
        if (ofTls && reason >= alertReasons && reason < alertReasons + 256)
            alertReceived = cast(short)(reason - alertReasons);
        else
            alertReceived = -1; // an earlier warning is not the cause

        const(char)* text = stls_error_text(code);
        TlsErrorKind kind;
        if (refusal != TlsErrorKind.none)
        {
            kind = refusal;
            text = null;
        }
        else if (alertReceived == Alert.noApplicationProtocol || alertSent == Alert.noApplicationProtocol)
            kind = TlsErrorKind.noCommonProtocol;
        else if (alertReceived >= 0)
            kind = TlsErrorKind.peerAlert;
        else if (reason == ERR_R_MALLOC_FAILURE)
            kind = TlsErrorKind.outOfMemory;
        else if (isClient && !established && ofTls && reason == SSL_R_CERTIFICATE_VERIFY_FAILED)
        {
            const verified = SSL_get_verify_result(ssl);
            kind = kindOf(verified);
            text = X509_verify_cert_error_string(verified);
        }
        else
            kind = established ? TlsErrorKind.protocol : TlsErrorKind.handshake;

        auto made = text is null ? TlsError(kind, refusalText(verdict, kind))
            : TlsError(kind, text[0 .. strlen(text)]);
        made.alertSent = alertSent;
        made.alertReceived = alertReceived;
        return end(made);
    }

    TlsStep end(in TlsError why)
    {
        ERR_clear_error();
        error = why;
        isOver = true;
        return TlsStep.failed;
    }

    static TlsErrorKind kindOf(long verified) @safe pure
    {
        switch (verified)
        {
            case X509_V_ERR_CERT_HAS_EXPIRED:
            case X509_V_ERR_CERT_NOT_YET_VALID:
                return TlsErrorKind.expired;
            case X509_V_ERR_HOSTNAME_MISMATCH:
            case X509_V_ERR_IP_ADDRESS_MISMATCH:
                return TlsErrorKind.wrongName;
            case X509_V_ERR_OUT_OF_MEM:
                return TlsErrorKind.outOfMemory;
            default:
                return TlsErrorKind.untrusted;
        }
    }

    static string refusalText(TrustVerdict verdict, TlsErrorKind kind) @safe pure
    {
        if (kind == TlsErrorKind.wrongName)
            return "the certificate is for another name";
        if (kind == TlsErrorKind.expired)
            return "a certificate is not valid at this time";
        if (verdict == TrustVerdict.unknownAuthority)
            return "the certificate leads to no trusted authority";
        if (verdict == TrustVerdict.revoked)
            return "a certificate was revoked";
        return "the system does not trust the certificate";
    }

    TlsStep handshake()
    {
        if (isOver)
            return TlsStep.failed;
        if (established)
            return TlsStep.done;
        const step = run(() => SSL_do_handshake(ssl));
        if (step != TlsStep.done)
            return step;
        // OpenSSL does not check that the server chose what was offered.
        if (isClient && !wasOffered(protocol))
        {
            auto why = TlsError(TlsErrorKind.protocol, "the server chose a protocol that was not offered");
            return end(why);
        }
        established = true;
        return TlsStep.done;
    }

    bool wasOffered(scope const(char)[] chosen) const
    {
        if (chosen.length == 0)
            return true;
        for (const(ubyte)[] rest = config.get.offered; rest.length; rest = rest[1 + rest[0] .. $])
            if (cast(const(char)[]) rest[1 .. 1 + rest[0]] == chosen)
                return true;
        return false;
    }

    const(char)[] protocol() const return scope
    {
        const(ubyte)* chosen;
        uint length;
        SSL_get0_alpn_selected(cast(SSL*) ssl, &chosen, &length);
        return cast(const(char)[]) chosen[0 .. length];
    }

    TlsStep read(scope ubyte[] plain, out size_t n)
    {
        if (isOver)
            return TlsStep.failed;
        if (plain.length == 0)
            return TlsStep.done;
        size_t got;
        auto into = plain.ptr;
        const room = plain.length;
        const step = run(() => SSL_read_ex(ssl, into, room, &got));
        n = got;
        return step;
    }

    TlsStep write(scope const(ubyte)[][] segments, out size_t n)
    {
        if (isOver)
            return TlsStep.failed;
        if (closing)
            return TlsStep.closed;
        while (segments.length && segments[0].length == 0)
            segments = segments[1 .. $];
        if (segments.length == 0)
            return TlsStep.done;
        size_t taken;
        foreach (segment; segments)
        {
            const left = tlsRecordContent - taken;
            taken += segment.length < left ? segment.length : left;
        }
        // The library is called only when the whole record fits: then it never
        // keeps plaintext that it asks to be given again (TLE4).
        if (outputLeft < taken + recordGrowth + reserved)
            return TlsStep.wantOutput;
        const(ubyte)* from = segments[0].ptr;
        ubyte[] joined;
        if (segments[0].length < taken)
        {
            // They are joined in the room that the record will take. The library
            // copies them before it hands over the record, and only what
            // `reserved` is for can leave before that.
            compactOutput();
            joined = output[outputEnd + reserved .. outputEnd + reserved + taken];
            size_t done;
            foreach (segment; segments)
            {
                const left = taken - done;
                const part = segment.length < left ? segment.length : left;
                memcpy(joined.ptr + done, segment.ptr, part);
                done += part;
            }
            from = joined.ptr;
        }
        size_t put;
        const step = run(() => SSL_write_ex(ssl, from, taken, &put));
        assert(step == TlsStep.done || step == TlsStep.failed, "a record did not fit its room");
        if (joined.length)
        {
            // The record covers all of it but the end.
            const covered = outputEnd > joined.ptr - output ? outputEnd - (joined.ptr - output) : 0;
            if (covered < taken)
                OPENSSL_cleanse(joined.ptr + covered, taken - covered);
        }
        n = put;
        return step;
    }

    TlsStep close()
    {
        if (isOver)
            return TlsStep.failed;
        if (closing)
            return TlsStep.done;
        if (!established)
        {
            closing = true; // there is nobody to tell yet
            return TlsStep.done;
        }
        if (outputLeft < alertRoom)
            return TlsStep.wantOutput;
        const step = run(() => SSL_shutdown(ssl) >= 0 ? 1 : -1); // 0: sent, and none received
        closing = step == TlsStep.done;
        return step;
    }

    // ── the transport, as the TLS library sees it ───────────────────────────

    /// The free part of the input, all in one piece.
    ubyte[] inputLeft() return scope
    {
        assert(!receiving, "the input is lent to the transport");
        if (inputStart != 0)
        {
            memmove(input, input + inputStart, inputEnd - inputStart);
            inputEnd -= inputStart;
            inputStart = 0;
        }
        return input[inputEnd .. inputRoom];
    }

    size_t feed(scope const(ubyte)[] cipher)
    {
        assert(!receiving, "the input is lent to the transport");
        if (inputStart == inputEnd)
            inputStart = inputEnd = 0;
        if (inputRoom - inputEnd < cipher.length)
            cast(void) inputLeft();
        const room = inputRoom - inputEnd;
        const n = cipher.length < room ? cipher.length : room;
        memcpy(input + inputEnd, cipher.ptr, n);
        inputEnd += n;
        return n;
    }

    size_t drain(scope ubyte[] cipher)
    {
        assert(!sending, "the output is lent to the transport");
        const n = cipher.length < waitingOutput ? cipher.length : waitingOutput;
        memcpy(cipher.ptr, output + outputStart, n);
        sent(n);
        return n;
    }

    void sent(size_t n) @safe pure
    {
        assert(n <= waitingOutput, "more was sent than there was");
        outputStart += n;
        if (outputStart == outputEnd)
            outputStart = outputEnd = 0;
    }

    /// Moves the output to the start of its room, unless it is being sent.
    void compactOutput()
    {
        if (sending || outputStart == 0)
            return;
        memmove(output, output + outputStart, waitingOutput);
        outputEnd -= outputStart;
        outputStart = 0;
    }

    /// Ciphertext for the library; 0 when there is none now.
    int take(scope ubyte[] into)
    {
        const waiting = inputEnd - inputStart;
        const n = into.length < waiting ? into.length : waiting;
        memcpy(into.ptr, input + inputStart, n);
        inputStart += n;
        return cast(int) n;
    }

    /// Ciphertext from the library; 0 when there is no room now.
    int give(scope const(ubyte)[] from)
    {
        if (outputRoom - outputEnd < from.length)
            compactOutput();
        const room = outputRoom - outputEnd;
        const n = from.length < room ? from.length : room;
        memcpy(output + outputEnd, from.ptr, n);
        outputEnd += n;
        return cast(int) n;
    }
}

/**
One end of a connection. It owns its memory, all of which is allocated when it
is created, and can be moved but not copied. A connection that fails stays
failed. An engine belongs to one thread at a time.
*/
struct TlsEngine
{
    private EngineBody* _body;

nothrow @nogc:

    @disable this(this);

    ~this() @trusted
    {
        if (_body is null)
            return;
        auto b = _body;
        _body = null;
        if (b.ssl !is null)
        {
            // Without this OpenSSL takes a connection that sent no alert for a
            // broken one and makes its session useless (TLV7).
            if (b.established && !b.isOver)
                SSL_set_shutdown(b.ssl, SSL_SENT_SHUTDOWN | SSL_RECEIVED_SHUTDOWN);
            SSL_free(b.ssl);
        }
        foreach (session; b.sessions[0 .. b.sessionCount])
            SSL_SESSION_free(session);
        destroy!false(b.config);
        if (b.keyLog !is null)
            pureFree(b.keyLog);
        pureFree(b);
    }

    /**
    The client side of a new connection to `name`.

    Params:
        config = trust, protocols and credentials
        name = the name the server's certificate has to be for; also sent to the
            server unless it is an address
        resume = a session of an earlier connection with an equal key
        at = the time at which certificates have to be valid, in seconds since
            1970; the system's clock is read if it is left out
    */
    static TlsResult!TlsEngine client(TlsClientConfig config, in PeerName name,
        TlsSession resume = TlsSession.init, long at = long.min) @trusted
    {
        if (!config.isSet || !name.isSet)
            return tlsErr!TlsEngine(TlsErrorKind.configuration, !config.isSet
                ? "a client needs a configuration" : "a client needs the name of its peer");
        if (!systemTakesTime && at != long.min && config.handle.get.trust.decider == Decider.system)
            return tlsErr!TlsEngine(TlsErrorKind.configuration, "this system judges certificates at no other time than now");
        TlsEngine engine;
        if (!engine.open(config.handle, config.handle.get.context))
            return tlsErr!TlsEngine(TlsErrorKind.outOfMemory, "no memory for a connection");
        scope (exit) ERR_clear_error();
        auto b = engine._body;
        b.isClient = true;
        b.name = name;
        SSL_set_connect_state(b.ssl);
        if (!name.isAddress && stls_set_server_name(b.ssl, name.ptr) != 1)
            return tlsErr!TlsEngine(TlsErrorKind.configuration, "the TLS library refused the peer's name");

        // For the library's own judgement. The other deciders do not look here.
        auto rules = SSL_get0_param(b.ssl);
        X509_VERIFY_PARAM_set_hostflags(rules,
            X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS | X509_CHECK_FLAG_NEVER_CHECK_SUBJECT);
        const named = name.isAddress ? X509_VERIFY_PARAM_set1_ip_asc(rules, name.ptr)
            : X509_VERIFY_PARAM_set1_host(rules, name.ptr, name.text.length);
        if (named != 1)
            return tlsErr!TlsEngine(TlsErrorKind.configuration, "the TLS library refused the peer's name");
        stls_set_time(b.ssl, at == long.min ? secondsNow : at);

        if (resume.isSet && SSL_set_session(b.ssl, resume.handle) != 1)
            return tlsErr!TlsEngine(TlsErrorKind.configuration, "the TLS library refused the session");
        return moved(engine);
    }

    /// The server side of a new connection.
    static TlsResult!TlsEngine server(TlsServerConfig config) @trusted
    {
        if (!config.isSet)
            return tlsErr!TlsEngine(TlsErrorKind.configuration, "a server needs a configuration");
        TlsEngine engine;
        if (!engine.open(config.handle, config.handle.get.identities[0].context))
            return tlsErr!TlsEngine(TlsErrorKind.outOfMemory, "no memory for a connection");
        SSL_set_accept_state(engine._body.ssl);
        return moved(engine);
    }

    private static TlsResult!TlsEngine moved(ref TlsEngine engine) @trusted
    {
        import core.lifetime : move;

        return tlsOk(move(engine));
    }

    private bool open(ref Handle!ConfigBody config, SSL_CTX* context) @system
    {
        import core.lifetime : emplace;

        scope (exit) ERR_clear_error();
        // One block: the state, then the room for one record each way.
        auto block = cast(ubyte*) pureMalloc(EngineBody.sizeof + inputRoom + outputRoom);
        if (block is null)
            return false;
        _body = emplace(cast(EngineBody*) block);
        _body.input = block + EngineBody.sizeof;
        _body.output = _body.input + inputRoom;
        _body.config = config;
        if (config.get.keyLog)
        {
            _body.keyLog = cast(char*) pureMalloc(keyLogRoom);
            if (_body.keyLog is null)
                return false;
        }
        auto method = transport();
        _body.ssl = method is null ? null : SSL_new(context);
        auto bio = _body.ssl is null ? null : BIO_new(method);
        if (bio is null)
            return false;
        BIO_set_data(bio, _body);
        BIO_set_init(bio, 1);
        SSL_set_bio(_body.ssl, bio, bio); // takes the one reference
        SSL_set_info_callback(_body.ssl, &noteAlert);
        return SSL_set_ex_data(_body.ssl, bodyIndex, _body) == 1;
    }

    /// The TLS library's own object, for tests.
    package SSL* connection() @system => _body.ssl;

@safe:

    /// False for a value that no factory made, and after a move.
    bool isSet() const pure => _body !is null;

    /// Hands over received bytes and returns how many were taken. The rest has
    /// to be offered again after the engine has worked on these.
    size_t feed(scope const(ubyte)[] cipher) => (() @trusted => _body.feed(cipher))();

    /// Says that the transport has ended: after the bytes fed so far, no more
    /// will come.
    void feedEnd() => cast(void)(_body.transportEnded = true);

    /// Copies out bytes to send and returns how many. They have to be sent in
    /// this order.
    size_t drain(scope ubyte[] cipher) => (() @trusted => _body.drain(cipher))();

    /// How many bytes `drain` would return into enough room.
    size_t pendingOutput() const pure => _body.waitingOutput;

    /**
    Lends the room for received bytes to a transport that fills it, instead of
    `feed`. It stays in place until `endReceive`; meanwhile the engine can still
    write and close, but not read. Empty when the engine has not yet worked on
    what it has.
    */
    ubyte[] beginReceive() return scope @trusted
    {
        auto room = _body.inputLeft;
        _body.receiving = true;
        return room;
    }

    /// Ends the loan and says how many bytes were received.
    void endReceive(size_t n) pure
    in (_body.receiving && n <= inputRoom - _body.inputEnd)
    {
        _body.receiving = false;
        _body.inputEnd += n;
    }

    /**
    Lends the bytes to send to a transport, instead of `drain`. They stay in
    place until `endSend`. Meanwhile every operation can be called, and what it
    has to send comes after them.
    */
    const(ubyte)[] beginSend() return scope @trusted
    in (!_body.sending, "the output is lent already")
    {
        _body.sending = true;
        return _body.output[_body.outputStart .. _body.outputEnd];
    }

    /// Ends the loan and says how many bytes were sent. The rest is lent next.
    void endSend(size_t n) pure
    in (_body.sending)
    {
        _body.sending = false;
        _body.sent(n);
    }

    /// Starts or continues the handshake.
    TlsStep handshake()
    in (!_body.receiving, "the transport still receives")
        => (() @trusted => _body.handshake())();

    /**
    Decrypts into `plain`; `n` says how much. Data that arrived before the end is
    returned before the step that reports the end.
    */
    TlsStep read(scope ubyte[] plain, out size_t n)
    in (_body.established || _body.isOver, "read before the handshake was done")
    in (!_body.receiving, "read while the transport receives")
        => (() @trusted => _body.read(plain, n))();

    /**
    Encrypts the start of `plain`, at most one record, and says in `n` how much.
    When `n` is 0 nothing was taken, and the caller is free to write something
    else next. Returns `closed` once this side has closed.
    */
    TlsStep write(scope const(ubyte)[] plain, out size_t n)
    in (_body.established || _body.isOver, "write before the handshake was done")
        => (() @trusted => _body.write((&plain)[0 .. 1], n))();

    /// The same for several pieces, as if they were one: they share the record.
    TlsStep write(scope const(ubyte)[][] segments, out size_t n)
    in (_body.established || _body.isOver, "write before the handshake was done")
        => (() @trusted => _body.write(segments, n))();

    /// Tells the peer that no more data comes, after everything written. Reading
    /// goes on.
    TlsStep close() => (() @trusted => _body.close())();

    /// The number of certificates the peer sent.
    size_t chainLength() const => (() @trusted => cast(size_t) stls_chain_length(cast(SSL*) _body.ssl))();

    /// The size of certificate `i` in DER form; 0 is the peer's own. It is copied
    /// into `der` if it fits there. 0 if there is none.
    size_t copyCertificate(size_t i, scope ubyte[] der) const
        => (() @trusted => i > int.max ? 0
            : stls_chain_der(cast(SSL*) _body.ssl, cast(int) i, der.ptr, der.length))();

    /// Answers `wantVerdict`. The engine checks the name itself as well.
    void supplyVerdict(TrustVerdict verdict)
    {
        _body.verdict = verdict;
        _body.hasVerdict = true;
    }

    /// Takes the key-log lines written since the last call, each ending in a
    /// line feed. 1 KiB of them is kept; the room has to hold all that is there.
    size_t takeKeyLog(scope char[] lines)
    {
        const n = _body.keyLogLength;
        if (n == 0 || n > lines.length)
            return 0;
        () @trusted { memcpy(lines.ptr, _body.keyLog, n); }();
        _body.keyLogLength = 0;
        return n;
    }

    /// Takes one session that a later connection may resume; not set if there is
    /// none. A server sends them with its data, so ask again after reading.
    TlsSession takeSession() @trusted
    {
        if (_body.sessionCount == 0)
            return TlsSession.init;
        return TlsSession.owning(_body.sessions[--_body.sessionCount]);
    }

    /// What a session of this connection is stored under.
    package TlsSessionKey sessionKey(ushort service) const
        => TlsSessionKey(_body.name, service, _body.config.get.id);

    /// Whether `takeSession` would return one.
    bool hasSession() const pure => _body.sessionCount != 0;

    /// Why the connection failed.
    TlsError error() const pure => _body.error;

const:

    /// Whether the handshake is complete.
    bool isEstablished() pure => _body.established;

    /// The application protocol both sides agreed on; empty if none.
    const(char)[] protocol() return scope => (() @trusted => _body.protocol)();

    /// Whether this connection continues an earlier session.
    bool isResumed() => (() @trusted => SSL_session_reused(cast(SSL*) _body.ssl) == 1)();

    /// Whether the peer's certificate was accepted without a check.
    bool certificateUnchecked()
        => _body.isClient && (() @trusted => _body.config.get.trust.handle.get.decider)() == Decider.nobody;

    /// The version of the protocol, such as "TLSv1.3".
    const(char)[] protocolVersion() @trusted
    {
        const text = SSL_get_version(cast(SSL*) _body.ssl);
        return text[0 .. strlen(text)];
    }
}

// ── what the TLS library calls ──────────────────────────────────────────────

private enum bodyIndex = 0; // the slot of a connection that belongs to its application

private EngineBody* bodyOf(const SSL* ssl) nothrow @nogc
    => cast(EngineBody*) SSL_get_ex_data(cast(SSL*) ssl, bodyIndex);

private __gshared BIO_METHOD* sharedMethod;

/// How the library reaches the engine's buffers. Made on first use and kept.
private BIO_METHOD* transport() nothrow @nogc
{
    import core.atomic : atomicLoad, cas;

    auto known = atomicLoad(*cast(shared) &sharedMethod);
    if (known !is null)
        return cast(BIO_METHOD*) known;
    auto made = BIO_meth_new(BIO_get_new_index() | BIO_TYPE_SOURCE_SINK, "sparkles:tls engine");
    if (made is null)
        return null;
    BIO_meth_set_write(made, &onWrite);
    BIO_meth_set_read(made, &onRead);
    BIO_meth_set_ctrl(made, &onControl);
    if (cas(cast(shared) &sharedMethod, cast(shared BIO_METHOD*) null, cast(shared) made))
        return made;
    BIO_meth_free(made); // another thread was first
    return cast(BIO_METHOD*) atomicLoad(*cast(shared) &sharedMethod);
}

private extern (C) nothrow @nogc
{
    int onRead(BIO* bio, char* into, int n)
    {
        stls_bio_no_retry(bio);
        const taken = (cast(EngineBody*) BIO_get_data(bio)).take(cast(ubyte[]) into[0 .. n]);
        if (taken > 0)
            return taken;
        stls_bio_retry(bio, 1);
        return -1;
    }

    int onWrite(BIO* bio, const(char)* from, int n)
    {
        stls_bio_no_retry(bio);
        const given = (cast(EngineBody*) BIO_get_data(bio)).give(cast(const(ubyte)[]) from[0 .. n]);
        if (given > 0)
            return given;
        stls_bio_retry(bio, 0);
        return -1;
    }

    c_long onControl(BIO*, int command, c_long, void*) => command == BIO_CTRL_FLUSH;

    void noteAlert(const SSL* ssl, int where, int value)
    {
        const description = value & 0xff;
        if ((where & SSL_CB_ALERT) && description != Alert.closeNotify && (where & SSL_CB_WRITE))
            bodyOf(ssl).alertSent = cast(short) description;
    }
}

package extern (C) nothrow @nogc
{
    /// Judges the peer with the verdict that the caller brought, or pauses.
    int decideForSystem(SSL* ssl, int* alert)
    {
        auto b = bodyOf(ssl);
        if (!b.hasVerdict)
            return -1;
        auto verdict = b.verdict;
        // Android's judgement does not cover the name.
        if (verdict == TrustVerdict.trusted && !stls_peer_matches(ssl, b.name.ptr, b.name.text.length, b.name.isAddress))
            verdict = TrustVerdict.wrongName;
        final switch (verdict)
        {
            case TrustVerdict.trusted:
                return 1;
            case TrustVerdict.unknownAuthority:
                *alert = Alert.unknownAuthority;
                b.refusal = TlsErrorKind.untrusted;
                return 0;
            case TrustVerdict.expired:
                *alert = Alert.certificateExpired;
                b.refusal = TlsErrorKind.expired;
                return 0;
            case TrustVerdict.wrongName:
                *alert = Alert.badCertificate;
                b.refusal = TlsErrorKind.wrongName;
                return 0;
            case TrustVerdict.revoked:
                *alert = Alert.certificateRevoked;
                b.refusal = TlsErrorKind.untrusted;
                return 0;
            case TrustVerdict.refused:
                *alert = Alert.certificateUnknown;
                b.refusal = TlsErrorKind.untrusted;
                return 0;
        }
    }

    /// The server's choice among the protocols the client offers.
    int chooseProtocol(SSL* ssl, const(ubyte)** chosen, ubyte* length, const(ubyte)* offered,
        uint offeredLength, void*)
    {
        const mine = bodyOf(ssl).config.get.offered;
        return SSL_select_next_proto(cast(ubyte**) chosen, length, mine.ptr, cast(uint) mine.length,
            offered, offeredLength) == OPENSSL_NPN_NEGOTIATED
            ? SSL_TLSEXT_ERR_OK : SSL_TLSEXT_ERR_ALERT_FATAL;
    }

    /// The server's certificate for the name that the client asks for.
    int chooseIdentity(SSL* ssl, int*, void*)
    {
        const asked = SSL_get_servername(ssl, TLSEXT_NAMETYPE_host_name);
        if (asked is null)
            return SSL_TLSEXT_ERR_NOACK;
        foreach (ref identity; bodyOf(ssl).config.get.identities)
            if (X509_check_host(identity.credentials.handle.get.leaf, asked, strlen(asked),
                    X509_CHECK_FLAG_NEVER_CHECK_SUBJECT, null) == 1)
            {
                SSL_set_SSL_CTX(ssl, identity.context);
                return SSL_TLSEXT_ERR_OK;
            }
        return SSL_TLSEXT_ERR_NOACK;
    }

    /// Keeps a session for `takeSession`; 1 takes over the reference.
    int keepSession(SSL* ssl, SSL_SESSION* session)
    {
        auto b = bodyOf(ssl);
        if (b.sessionCount == b.sessions.length)
            return 0;
        b.sessions[b.sessionCount++] = session;
        return 1;
    }

    /// Keeps a line of the key log if all of it fits.
    void keepKeyLine(const SSL* ssl, const(char)* line)
    {
        auto b = bodyOf(ssl);
        const n = strlen(line);
        if (b.keyLog is null || keyLogRoom - b.keyLogLength < n + 1)
            return;
        memcpy(b.keyLog + b.keyLogLength, line, n);
        b.keyLog[b.keyLogLength + n] = '\n';
        b.keyLogLength += n + 1;
    }
}
