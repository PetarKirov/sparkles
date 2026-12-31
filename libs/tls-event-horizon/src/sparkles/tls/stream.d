/**
TLS over a byte stream of `sparkles:event-horizon` (section 5 of
`docs/specs/tls/SPEC.md`): `connectTls` and `acceptTls` make a $(LREF TlsStream)
of a connected stream, and it has the same operations.

$(B Loop-side module), because a verdict of the operating system needs worker
threads. The streams themselves run on every fiber executor.
*/
module sparkles.tls.stream;

import core.lifetime : move;
import core.stdc.errno : EPIPE;
import core.time : Duration, seconds;

import sparkles.base.expected : err, Expected, ok;

import sparkles.event_horizon.address : SockAddr;
import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.capability : hasDeadlineTimer, isFiberExecutor;
import sparkles.event_horizon.detached_pool : DetachedPool;
import sparkles.event_horizon.errors : ErrorKind, IoError, ioErr, IoErrorStage, ioOk, IoResult,
    NoGcHook, OpKind;
import sparkles.event_horizon.net : isByteStream, maxSendSegments, SendResult;
import sparkles.event_horizon.scope_ : withGrace;

import sparkles.tls.config : TlsClientConfig, TlsServerConfig;
import sparkles.tls.engine : TlsEngine, TlsStep;
import sparkles.tls.errors : TlsError, TlsErrorKind;
import sparkles.tls.name : PeerName;
import sparkles.tls.sessions : TlsSession, TlsSessionKey, TlsSessionStore;
import sparkles.tls.trust : systemTrust, SystemTrustError, TlsTrust;
import sparkles.tls.verdict : PeerChain, systemVerdict, TrustVerdict;

/// The longest time that closing a stream waits for a peer that does not
/// receive.
enum Duration tlsCloseLimit = 1.seconds;

/// Why there is no TLS stream: the transport failed, or TLS did.
struct TlsFailure
{
    TlsError tls; /// valid unless `ofTransport`
    IoError io;   /// valid if `ofTransport`; a cancellation is one, too

    /// Whether the transport failed and not TLS.
    bool ofTransport() const @safe pure nothrow @nogc => tls.kind == TlsErrorKind.none;

    ///
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        import sparkles.base.text.writers : writeInteger;

        if (!ofTransport)
            return tls.toString(w);
        put(w, "transport: ");
        put(w, io.context.length ? io.context : "failed");
        if (io.code != 0)
        {
            put(w, ", code ");
            writeInteger(w, io.code);
        }
    }
}

/// The result of $(LREF connectTls) and $(LREF acceptTls).
alias TlsStreamResult(S, X) = Expected!(TlsStream!(S, X), TlsFailure, NoGcHook);

/// What a client may add to a connection.
struct TlsConnectOptions
{
    /// Resumes a session of this store, and puts new ones there. It has to
    /// outlive the stream and belongs to the thread of its loop.
    TlsSessionStore* sessions;

    /// The port of the origin, not that of a proxy: a part of a session's key.
    ushort service;

    /// The time at which certificates have to be valid, in seconds since 1970;
    /// the system's clock is read if it is left out.
    long at = long.min;

    /// Who answers when the operating system judges; a test's own.
    package Judge judge = &systemVerdict;
}

package alias Judge = TrustVerdict function(ref const PeerChain, in PeerName, long) @safe nothrow @nogc;

/**
Does the handshake of a client on `stream` and returns when it is complete.

Nothing of a failed attempt remains: the stream is closed. The handshake ends at
the deadline or the cancellation of the caller's scope, also while the operating
system is asked about the certificate. That runs on another thread.

Params:
    exec = the executor whose fiber this is; it outlives the stream
    stream = connected, and nothing was sent or received yet
    config = trust, protocols and credentials
    name = the name the server's certificate has to be for
    options = sessions, and the time
*/
TlsStreamResult!(S, X) connectTls(X, S)(ref X exec, S stream, TlsClientConfig config,
    in PeerName name, TlsConnectOptions options = TlsConnectOptions.init)
if (isFiberExecutor!X && hasDeadlineTimer!X && isByteStream!S)
{
    if (options.at == long.min)
        options.at = secondsNow;
    TlsSession resume;
    if (options.sessions !is null && config.isSet)
        resume = options.sessions.take(TlsSessionKey(name, options.service, config));
    auto engine = TlsEngine.client(config, name, move(resume), options.at);
    if (engine.hasError)
        return err!(TlsStream!(S, X), NoGcHook)(TlsFailure(engine.error));
    auto secured = TlsStream!(S, X)((() @trusted => &exec)(), move(stream), move(engine.value));
    secured._sessions = options.sessions;
    secured._service = options.service;
    TlsFailure why;
    return secured.shake(options.judge, name, options.at, why) ? ok!(TlsFailure, NoGcHook)(move(secured))
        : err!(TlsStream!(S, X), NoGcHook)(why);
}

/// The same for the side that accepted `stream`.
TlsStreamResult!(S, X) acceptTls(X, S)(ref X exec, S stream, TlsServerConfig config)
if (isFiberExecutor!X && hasDeadlineTimer!X && isByteStream!S)
{
    auto engine = TlsEngine.server(config);
    if (engine.hasError)
        return err!(TlsStream!(S, X), NoGcHook)(TlsFailure(engine.error));
    auto secured = TlsStream!(S, X)((() @trusted => &exec)(), move(stream), move(engine.value));
    TlsFailure why;
    return secured.shake(null, PeerName.init, 0, why) ? ok!(TlsFailure, NoGcHook)(move(secured))
        : err!(TlsStream!(S, X), NoGcHook)(why);
}

/// Why $(LREF awaitSystemTrust) has no trust.
struct AwaitedTrustError
{
    IoError io;             /// the question had no answer, for example after a cancellation
    SystemTrustError tried; /// valid if `wasAnswered`: no authority was found
    bool wasAnswered;       /// which of them it is
}

/// `systemTrust` on another thread, because it reads files. The caller waits, but
/// not longer than its scope allows.
Expected!(TlsTrust, AwaitedTrustError, NoGcHook) awaitSystemTrust() @trusted nothrow @nogc
{
    static struct Question
    {
        TlsTrust trust;
        SystemTrustError error; // if there is no trust

        static void work(ref Question q) nothrow @nogc
        {
            auto found = systemTrust();
            if (found.hasValue)
                q.trust = found.value;
            else
                q.error = found.error;
        }
    }

    Question q;
    auto ran = workers.run(q, &Question.work);
    if (ran.hasError)
        return err!(TlsTrust, NoGcHook)(AwaitedTrustError(ran.error));
    if (q.trust.isSet)
        return ok!(AwaitedTrustError, NoGcHook)(q.trust);
    return err!(TlsTrust, NoGcHook)(AwaitedTrustError(IoError.init, q.error, true));
}

/**
An encrypted stream over an `S`, on fibers of an `X`. It can be moved but not
copied, while no fiber uses it.

One fiber may receive while another one sends. Its operations and their results
are those of the stream beneath, with these differences:

$(UL
    $(LI `recvInto` returns zero when the peer has said that it is finished. When
        the transport ends without that, it fails with `connectionReset`, and
        `isTruncated` is set: somebody may have cut the data short.)
    $(LI `shutdownSend` sends a message, and so can wait and be cancelled.)
    $(LI `accepted` of a `sendAll` that failed counts the bytes that were
        encrypted. After a cancellation the stream can go on: what was encrypted
        and not sent goes first in the next call.)
    $(LI A failure of TLS itself has the kind `other`, and `error` explains it.)
)
*/
struct TlsStream(S, X)
{
    private X* _exec;
    package S _stream;
    package TlsEngine _engine;
    private Admission _turn = Admission(1); // of sending; through `take` and `giveBack`
    package Pinned _pinned;
    private TlsSessionStore* _sessions;
    private ushort _service;
    private bool _truncated, _sendFailed;
    private IoError _sendError;

    @disable this(this);

    private this(X* exec, S stream, TlsEngine engine)
    {
        _exec = exec;
        _stream = move(stream);
        _engine = move(engine);
    }

    /// Parks until at least one byte is there and returns how many were stored.
    IoResult!uint recvInto(scope ubyte[] memory)
    in (_engine.isSet, "receive on a closed stream")
    in (memory.length > 0, "zero bytes received would mean the end of the stream")
    {
        if (memory.length > maxTransfer)
            memory = memory[0 .. maxTransfer];
        for (;;)
        {
            size_t n;
            const step = _engine.read(memory, n);
            keepSessions();
            final switch (step)
            {
                case TlsStep.done:
                    if (n > 0)
                        return ioOk(cast(uint) n);
                    break;
                case TlsStep.closed:
                    return ioOk(0u);
                case TlsStep.truncated:
                    _truncated = true;
                    return ioErr!uint(ErrorKind.connectionReset, OpKind.recv, 0, IoErrorStage.completion,
                        "the connection ended and the peer had not said that it was finished");
                case TlsStep.failed:
                    sayWhy();
                    return ioErr!uint(broken(OpKind.recv));
                case TlsStep.wantOutput:
                    auto turn = take();
                    if (turn.hasError)
                        return ioErr!uint(turn.error);
                    auto sent = flush();
                    giveBack();
                    if (sent.hasError)
                        return ioErr!uint(sent.error);
                    break;
                case TlsStep.wantInput:
                    // An answer to the peer. Whoever sends now takes it along.
                    if (_engine.pendingOutput != 0 && !_sendFailed && tryTake())
                    {
                        cast(void) flush(); // the peer may still have something to say
                        giveBack();
                    }
                    auto got = receive();
                    if (got.hasError)
                        return ioErr!uint(got.error);
                    break;
                case TlsStep.wantVerdict:
                    assert(false, "the handshake is over");
            }
        }
    }

    /// Sends the segments in order as if they were one: small ones share a
    /// record.
    SendResult sendAll(scope const(ubyte)[][] segments...)
    in (_engine.isSet, "send on a closed stream")
    in (segments.length <= maxSendSegments)
    {
        SendResult result;
        const(ubyte)[][maxSendSegments] memory;
        auto rest = memory[0 .. 0];
        foreach (segment; segments)
            if (segment.length > 0)
            {
                memory[rest.length] = segment;
                rest = memory[0 .. rest.length + 1];
            }
        if (rest.length == 0)
            return result;

        result.status = take();
        if (result.hasError)
            return result;
        scope (exit)
            giveBack();
        while (rest.length > 0)
        {
            if (_sendFailed) // before anything is taken
            {
                result.status = ioErr!void(_sendError);
                return result;
            }
            size_t n;
            const step = _engine.write(rest, n);
            result.accepted += n;
            for (; rest.length > 0 && n >= rest[0].length; rest = rest[1 .. $])
                n -= rest[0].length;
            if (n > 0)
                rest[0] = rest[0][n .. $];

            if (step == TlsStep.closed)
            {
                result.status = ioErr!void(ErrorKind.connectionReset, OpKind.send, EPIPE,
                    IoErrorStage.submit, "the sending direction has ended");
                return result;
            }
            auto sent = flush();
            result.status = step == TlsStep.failed ? ioErr!void(broken(OpKind.send)) : sent;
            if (result.hasError)
                return result;
        }
        return result;
    }

    /// Tells the peer that no more data comes, after everything sent. Receiving
    /// goes on.
    IoResult!void shutdownSend()
    in (_engine.isSet, "shutdown of a closed stream")
    {
        auto turn = take();
        if (turn.hasError)
            return turn;
        scope (exit)
            giveBack();
        for (;;)
        {
            const step = _engine.close();
            auto sent = flush();
            if (step == TlsStep.failed)
                return ioErr!void(broken(OpKind.shutdown));
            if (sent.hasError || step == TlsStep.done)
                return sent;
        }
    }

    /// This end's address.
    IoResult!SockAddr localAddress() const => _stream.localAddress();

    /// The peer's address.
    IoResult!SockAddr peerAddress() const => _stream.peerAddress();

    /**
    Tells the peer that this side is finished, unless the connection has failed,
    and closes the stream; idempotent. It waits for at most $(LREF tlsCloseLimit),
    also when the caller's scope is cancelled. Dropping the value closes the stream
    at once, and the peer sees that it was cut.
    */
    void close()
    {
        if (!_engine.isSet)
            return;
        assert(_pinned.uses == 0, "a TLS stream was closed while another fiber sends on it");
        if (_engine.isEstablished && !_sendFailed && _engine.error.kind == TlsErrorKind.none)
            cast(void) withGrace!((ref sc) { cast(void) shutdownSend(); })(*_exec, tlsCloseLimit);
        _stream.close();
        destroy(_engine);
    }

    /// The connection's properties: the protocol that was agreed on, whether it
    /// resumed a session, the peer's certificates.
    ref const(TlsEngine) connection() const return => _engine;

    /// Why TLS failed; of the kind `none` if it did not.
    TlsError error() const => _engine.isSet ? _engine.error : TlsError.init;

    /// Whether the transport ended before the peer said that it was finished.
    bool isTruncated() const => _truncated;

    /// `TlsEngine.takeKeyLog`. The lines of a handshake fit in 1 KiB.
    size_t takeKeyLog(scope char[] lines) => _engine.takeKeyLog(lines);

private:
    /// The most bytes one call returns; the count has to fit.
    enum size_t maxTransfer = 1 << 30;

    /// Does the handshake. False if it failed, for the reason `why`.
    bool shake(Judge judge, in PeerName name, long at, out TlsFailure why)
    {
        bool unreached(IoError error)
        {
            why.io = error;
            return false;
        }

        for (;;)
        {
            const step = _engine.handshake();
            if (step == TlsStep.failed)
            {
                sayWhy();
                why.tls = _engine.error;
                return false;
            }
            auto sent = flush();
            // A peer that has gone may have said why, so listen before giving up.
            if (sent.hasError && (step != TlsStep.wantInput || sent.error.kind == ErrorKind.cancelled))
                return unreached(sent.error);
            final switch (step)
            {
                case TlsStep.done:
                    keepSessions();
                    return true;
                case TlsStep.wantOutput:
                    break;
                case TlsStep.wantInput:
                    auto got = receive();
                    if (got.hasError)
                        return unreached(got.error);
                    break;
                case TlsStep.wantVerdict:
                    auto verdict = ask(judge, _engine, name, at);
                    if (verdict.hasError)
                        return unreached(verdict.error);
                    _engine.supplyVerdict(verdict.value);
                    break;
                case TlsStep.closed, TlsStep.truncated:
                    return unreached(IoError(ErrorKind.connectionReset, 0, OpKind.recv,
                        IoErrorStage.completion, "the peer ended the connection during the handshake"));
                case TlsStep.failed:
                    assert(false, "handled above");
            }
        }
    }

    /// Waits for this fiber's turn to send.
    IoResult!void take()
    {
        ++_pinned.uses;
        auto taken = _turn.acquire(*_exec);
        if (taken.hasError)
            --_pinned.uses;
        return taken;
    }

    bool tryTake()
    {
        const taken = _turn.tryAcquire();
        _pinned.uses += taken;
        return taken;
    }

    void giveBack()
    {
        --_pinned.uses;
        _turn.release();
    }

    /// Receives ciphertext, or notes the end of the transport.
    IoResult!void receive()
    {
        auto got = _stream.recvInto(_engine.beginReceive());
        _engine.endReceive(got.hasError ? 0 : got.value);
        if (got.hasError)
            return ioErr!void(got.error);
        if (got.value == 0)
            _engine.feedEnd();
        return ioOk();
    }

    /// Sends all that the engine has. The caller has the turn.
    IoResult!void flush()
    {
        while (_engine.pendingOutput != 0)
        {
            if (_sendFailed)
                return ioErr!void(_sendError);
            auto sent = (() @trusted { // `endSend` ends the loan
                const(ubyte)[][1] cipher = [_engine.beginSend()];
                return _stream.sendAll(cipher[]);
            })();
            _engine.endSend(sent.accepted);
            if (!sent.hasError)
                continue;
            if (sent.status.error.kind != ErrorKind.cancelled)
            {
                _sendFailed = true;
                _sendError = sent.status.error;
            }
            return sent.status;
        }
        return ioOk();
    }

    /// Sends the alert that a failure left, if it is this fiber's turn. A peer
    /// that does not receive it cannot hold up the failure for long.
    void sayWhy()
    {
        if (_engine.pendingOutput == 0 || _sendFailed || !tryTake())
            return;
        cast(void) withGrace!((ref sc) { cast(void) flush(); })(*_exec, tlsCloseLimit);
        giveBack();
    }

    IoError broken(OpKind op) const @safe pure nothrow @nogc
        => IoError(_engine.error.kind == TlsErrorKind.outOfMemory ? ErrorKind.resourceExhausted
            : ErrorKind.other, 0, op, IoErrorStage.completion, "TLS failed; the stream's error says why");

    void keepSessions()
    {
        if (_sessions is null || !_engine.hasSession)
            return;
        const key = _engine.sessionKey(_service);
        do
            _sessions.put(key, _engine.takeSession());
        while (_engine.hasSession);
    }
}

private:

/// Finds a move of a stream that a fiber uses. It is a type of its own because a
/// hook in one that holds pointers would make every move `@system`.
struct Pinned
{
    uint uses;

    @disable this(this);

    void opPostMove(ref const Pinned) const @safe pure nothrow @nogc
    {
        assert(uses == 0, "a TLS stream was moved while a fiber sends on it");
    }
}

long secondsNow() @trusted nothrow @nogc
{
    import core.stdc.time : time;

    return time(null);
}

/// For questions to the operating system that block. They live as long as the
/// process, because an abandoned question may. One that finds no worker free
/// waits as long as its caller does.
__gshared DetachedPool workers = DetachedPool(maxWorkers: 8, maxWaiting: 1 << 20);

/// Asks `judge` on a worker. The question owns all that the worker touches.
IoResult!TrustVerdict ask(Judge judge, ref const TlsEngine engine, in PeerName name, long at)
    @trusted nothrow @nogc
{
    static struct Question
    {
        Judge judge;
        PeerChain chain;
        PeerName name;
        long at;
        TrustVerdict answer = TrustVerdict.refused;

        static void work(ref Question q) nothrow @nogc
        {
            q.answer = q.judge(q.chain, q.name, q.at);
        }
    }

    Question q = Question(judge, PeerChain.of(engine), name, at);
    auto ran = workers.run(q, &Question.work);
    return ran.hasError ? ioErr!TrustVerdict(ran.error) : ioOk(q.answer);
}
