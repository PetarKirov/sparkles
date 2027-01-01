/**
One request and its response on a connection of its own: the driver that connects
the engine of `sparkles:http` with a stream and with time. The client's types are
handles to this one.
*/
module sparkles.http.exchange;

import core.lifetime : emplace, move;
import core.memory : GC;
import core.time : Duration, MonoTime, seconds;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.memory_source : MemorySource, SourcedArray;

import sparkles.event_horizon.address : SockAddr, unixSocket;
import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.connect_racer : RacePhase;
import sparkles.event_horizon.connector : ConnectFailure, connectHost, ConnectOptions;
import sparkles.event_horizon.errors : ErrorKind, IoError, NoGcHook;
import sparkles.event_horizon.scope_ : checkCancellation, protect, Scope, withDeadline, withScope;

import sparkles.http.errors : HttpError, HttpErrorKind, HttpLimit, HttpPhase, HttpResult, Processed;
import sparkles.http.failure : ClientError, unsent;
import sparkles.http.fields : Fields;
import sparkles.http.http1 : BodySize, Http1Client, Http1Event, Received, RequestLine;
import sparkles.http.states : SideState;
import sparkles.http.stream : HttpConnection, HttpStream;
import sparkles.http.url : Scheme, Url;

import sparkles.tls.name : PeerName;
import sparkles.tls.stream : connectTls, TlsConnectOptions, TlsFailure;

/// How much is sent in one call. Progress of sending shows in steps of this size.
private enum size_t sendStep = 32 * 1024;

/// H1C6: how long a body waits for `100 Continue`.
private enum Duration continueTime = 1.seconds;

/// What became of the request's body (HC3).
enum RequestBody : ubyte
{
    sent,       /// all of it was sent, or there was none
    unfinished, /// it is still being sent
    stopped,    /// the rest is not sent: the server answered without it, or the connection broke
}

/// What a fiber of the caller waits for, which decides about the time it has.
private enum Waits : ubyte
{
    head,   /// the response
    body_,  /// its body
    upload, /// the request to be sent
}

/// The state of one exchange. It stays where it is, because two fibers use it.
package struct Exchange(C)
{
    private alias X = C.Exec;
    private alias N = C.Net;
    alias Stream = HttpStream!(N, X);

    @disable this(this);

    C* client;
    Http1Client engine;
    Stream stream;
    Url url;
    private
    {
        SourcedArray!ubyte _input; // received; the first `_used` bytes are done with
        size_t _used;

        ClientError _failure; // once its kind is not `none`, nothing else happens
        IoError _receiveError;
        bool _inOrder; // the end of what is received
        IoError _sendError;   // sending has failed, and the response may still come
        bool _sendFailed;
        bool _headReceived, _isOver;

        MonoTime _progressAt, _totalUntil = MonoTime.max;
        MonoTime _sentAt = MonoTime.max;  // the request, or as much as will be sent
        bool _sourceWaits;                // the program has nothing to send now
        Duration _headTime, _bodyIdleTime;
        Scope!X* _waiting; // of the fiber that waits for the response

        // The fiber that sends a body from a source.
        void* _source;
        bool _uploading, _abandoned;
        Scope!X* _upload;
        Admission _uploadEnd, _continue; // free once it has happened
    }

    static Exchange* make(C* client) @trusted
    {
        auto memory = client.config.memory;
        auto block = memory(null, Exchange.sizeof);
        if (block is null)
            return null;
        auto made = cast(Exchange*) block;
        emplace(made);
        emplace(&made._uploadEnd, 1, 1);
        emplace(&made._continue, 1, 1);
        // A stream of a test's network refers to memory of the collector.
        GC.addRange(block, Exchange.sizeof);
        made.client = client;
        ++client.exchanges;
        emplace(&made.engine, client.config.limits, memory);
        emplace(&made._input, memory);
        return made;
    }

    /// Ends whatever still runs, closes the connection, and frees the exchange.
    void dispose()
    {
        const isWhole = _isOver && requestBody == RequestBody.sent && _failure.kind == HttpErrorKind.none;
        endUpload();
        if (isWhole)
            stream.close();
        else
            stream.drop();
        auto memory = client.config.memory;
        --client.exchanges;
        destroy!false(this);
        (() @trusted {
            GC.removeRange(&this);
            memory(&this, 0);
        })();
    }

    ref const(ClientError) failure() const return => _failure;

    private MonoTime now() => client.env.cap!"clock".now;

    // ── the request ─────────────────────────────────────────────────────────

    void setTimes(Duration head, Duration bodyIdle, Duration total)
    {
        const start = now;
        _headTime = head;
        _bodyIdleTime = bodyIdle;
        if (total != Duration.max)
            _totalUntil = start + total;
    }

    /// Gives the head to the engine, before there is a connection.
    bool prepare(in RequestLine line, BodySize size, scope const(Fields)* fields, scope const(char)[] userAgent)
    {
        Fields none, more = Fields(client.config.memory);
        if (fields is null)
            fields = (() @trusted => &none)();
        if (userAgent.length && fields.get("User-Agent").isMissing)
        {
            auto added = more.add("User-Agent", userAgent);
            if (added.hasError)
                return failed(ClientError(added.error));
        }
        auto made = engine.request(line, url.origin, size, *fields, (() @trusted => &more)());
        return made.hasError ? failed(ClientError(made.error)) : true;
    }

    /// Connects, over the Unix-domain socket `path` if there is one.
    bool connect(scope const(char)[] path, Duration limit)
    {
        const start = now;
        MonoTime until = start + limit;
        if (_totalUntil < until)
            until = _totalUntil;
        PeerName name;
        const isSecure = url.origin.scheme == Scheme.https;
        if (isSecure)
        {
            auto parsed = PeerName.parse(url.origin.host.text);
            if (parsed.hasError)
            {
                auto error = unsent(HttpErrorKind.invalidRequest, "TLS cannot verify such a host");
                error.tls = parsed.error;
                return failed(error);
            }
            name = parsed.value;
            if (!prepareTls(until - start))
                return false;
        }
        // No struct literal: LDC 1.42 takes that for a call of `opCall`.
        Ready!C ready = {client, (() @trusted => &name)(), url.origin.port, isSecure};
        if (path.length)
            return connectUnix(path, until - now, ready);

        ConnectOptions options = client.config.connect;
        options.race.deadline = until - now;
        auto made = connectHost(*client.exec, client.env.cap!"net", client.env.cap!"resolver",
            client.env.cap!"clock", unbracketed(url.origin.host.text), url.origin.port, ready,
            client.filter, options);
        if (made.hasError)
            return failed(explain(made.error));
        stream = move(made.value);
        _progressAt = now;
        return true;
    }

    private bool connectUnix(scope const(char)[] path, Duration limit, ref Ready!C ready)
    {
        auto address = unixSocket(path);
        if (address.hasError)
            return failed(unsent(HttpErrorKind.invalidRequest, "this cannot be the path of a Unix-domain socket",
                HttpPhase.request, address.error));
        ConnectFailure!TlsFailure why;
        bool made;
        cast(void) withDeadline!((ref sc) {
            auto plain = client.env.cap!"net".connect(address.value, client.config.connect.stream);
            if (plain.hasError)
            {
                why.error = plain.error;
                return;
            }
            auto got = ready(move(plain.value));
            if (got.hasError)
            {
                why.fromReady = true;
                why.readyError = got.error;
                return;
            }
            stream = move(got.value);
            made = true;
        })(*client.exec, limit);
        if (made)
        {
            _progressAt = now;
            return true;
        }
        if (!why.fromReady && why.error.kind == ErrorKind.unsupported)
            return failed(unsent(HttpErrorKind.invalidRequest, "this system has no Unix-domain sockets",
                HttpPhase.request, why.error));
        why.report.phase = wasCancelled(why) && !isInterrupted ? RacePhase.deadline : RacePhase.connect;
        return failed(explain(why));
    }

    // The trust of the system is read when it is needed first.
    private bool prepareTls(Duration limit)
    {
        import sparkles.tls.config : TlsClientConfig;
        import sparkles.tls.stream : awaitSystemTrust;

        if (client.tls.isSet)
            return true;
        ClientError error = unsent(HttpErrorKind.timeout, "the system's trust was not read in time", HttpPhase.connect);
        bool done;
        cast(void) withDeadline!((ref sc) {
            auto trust = client.config.trust;
            if (!trust.isSet)
            {
                auto found = awaitSystemTrust();
                if (found.hasError)
                {
                    if (found.error.wasAnswered)
                        error = unsent(HttpErrorKind.tls, "the system has no authorities to trust", HttpPhase.connect);
                    return;
                }
                trust = found.value;
            }
            static immutable string[1] protocols = ["http/1.1"];
            auto made = TlsClientConfig.create(trust, protocols[], client.config.credentials);
            if (made.hasError)
            {
                error = unsent(HttpErrorKind.tls, "the configuration of TLS was refused", HttpPhase.connect);
                error.tls = made.error;
                return;
            }
            client.tls = made.value;
            done = true;
        })(*client.exec, limit);
        if (done)
            return true;
        return failed(isInterrupted ? cancelledError(HttpPhase.connect) : error);
    }

    private bool isInterrupted() => checkCancellation(*client.exec).hasError;

    private static ClientError cancelledError(HttpPhase phase)
        => unsent(HttpErrorKind.cancelled, "the caller was cancelled", phase);

    private static bool wasCancelled(const ConnectFailure!TlsFailure why)
        => why.fromReady ? why.readyError.ofTransport && why.readyError.io.kind == ErrorKind.cancelled
            : why.error.kind == ErrorKind.cancelled;

    private ClientError explain(const ConnectFailure!TlsFailure why)
    {
        if (isInterrupted)
            return cancelledError(HttpPhase.connect);
        ClientError error;
        if (why.fromReady && !why.readyError.ofTransport)
        {
            error = unsent(HttpErrorKind.tls, "the handshake failed", HttpPhase.connect);
            error.tls = why.readyError.tls;
        }
        else if (why.fromReady)
            error = unsent(HttpErrorKind.connect, "the connection broke during the handshake", HttpPhase.connect);
        else
            final switch (why.report.phase)
            {
                case RacePhase.lookup:
                    error = unsent(HttpErrorKind.resolve, "the host has no address", HttpPhase.connect);
                    break;
                case RacePhase.filter:
                    error = unsent(HttpErrorKind.connect, "the filter refused every address", HttpPhase.connect);
                    break;
                case RacePhase.connect:
                case RacePhase.deadline:
                    error = unsent(HttpErrorKind.connect, "no address could be connected to", HttpPhase.connect);
                    break;
            }
        if (why.report.phase == RacePhase.deadline)
        {
            error.http.kind = HttpErrorKind.timeout;
            error.http.rule = "no connection in time";
        }
        error.io = why.fromReady ? why.readyError.io : why.error;
        return error;
    }

    // ── sending ─────────────────────────────────────────────────────────────

    /// Sends a request without a body.
    bool sendHead()
    {
        cast(void) wait(Waits.upload, () => flush());
        if (_failure.kind != HttpErrorKind.none)
            return false;
        _sentAt = now;
        return true;
    }

    /// Starts to send a request whose body comes from `source`.
    bool startUpload(Source)(Source* source)
    {
        _source = (() @trusted => cast(void*) source)();
        _uploading = true;
        if (client.scope_.trySpawn((() @trusted => &runUpload!Source)()))
            return true;
        _uploading = false;
        return failed(unsent(HttpErrorKind.outOfMemory, "no fiber to send the body"));
    }

    private void runUpload(Source)()
    {
        if (!_abandoned)
            cast(void) withScope!((ref sc) {
                _upload = (() @trusted => &sc)();
                scope (exit)
                    _upload = null;
                upload(*(() @trusted => cast(Source*) _source)());
            })(*client.exec);
        _uploading = _sourceWaits = false;
        _sentAt = now;
        _uploadEnd.release();
    }

    private void upload(Source)(ref Source source)
    {
        static if (__traits(compiles, { enum bool b = Source.isImmediate; }))
            enum bool isImmediate = Source.isImmediate;
        else
            enum bool isImmediate = false;

        if ((!isImmediate || engine.waitsForContinue) && !flush())
            return;
        awaitContinue();
        for (;;)
        {
            if (!engine.takesData) // H1C5, or a failure
                return;
            _sourceWaits = true;
            auto piece = source.next;
            _sourceWaits = false;
            _progressAt = now;
            if (_abandoned || !engine.takesData || isInterrupted)
                return;
            if (piece.hasError)
                return failUpload(ClientError(HttpError(HttpErrorKind.body_, HttpPhase.sendBody, engine.processed,
                    rule: "the source of the body failed"), ioErrorOf(piece.error)));
            const(ubyte)[] bytes = (() @trusted => cast(const(ubyte)[]) piece.value)(); // lent until the next call
            auto taken = bytes.length ? engine.sendData(bytes) : engine.finish;
            if (taken.hasError)
                return failUpload(ClientError(taken.error));
            const sent = flush();
            static if (__traits(compiles, source.released(size_t.init)))
                source.released(bytes.length);
            if (!sent || bytes.length == 0)
                return;
        }
    }

    // H1C6.
    private void awaitContinue()
    {
        if (!engine.waitsForContinue)
            return;
        bool came;
        cast(void) withDeadline!((ref sc) { came = !_continue.acquire(*client.exec).hasError; })(*client.exec,
            continueTime);
        if (engine.waitsForContinue && !isInterrupted)
            engine.stopWaiting;
        _progressAt = now;
    }

    private void failUpload(ClientError error)
    {
        cast(void) failed(error);
        if (_waiting !is null)
            _waiting.cancel();
    }

    /// Ends the fiber that sends the body, and waits until it has ended.
    private void endUpload()
    {
        if (!_uploading)
            return;
        _abandoned = true;
        if (_upload !is null)
            _upload.cancel();
        cast(void) protect!(() => _uploadEnd.acquire(*client.exec))(*client.exec);
    }

    RequestBody requestBody() const
        => engine.isBodyStopped || _sendFailed ? RequestBody.stopped
            : _uploading || engine.ours == SideState.body_ ? RequestBody.unfinished : RequestBody.sent;

    /// Waits until the body is sent. Its failure does not touch the response.
    bool finishUpload(out ClientError error)
    {
        if (_uploading)
        {
            bool taken;
            const ended = wait(Waits.upload, () => taken = !_uploadEnd.acquire(*client.exec).hasError);
            if (taken)
                _uploadEnd.release(); // for whoever asks next
            if (!ended)
            {
                error = _failure;
                return false;
            }
        }
        if (requestBody == RequestBody.sent)
            return true;
        error = _failure.kind != HttpErrorKind.none ? _failure
            : ClientError(HttpError(HttpErrorKind.reset, HttpPhase.sendBody, engine.processed,
                rule: "the rest of the body was not sent"), _sendError);
        return false;
    }

    // The program's own pieces: `open`.

    /// The program decides when to send a body, and its pauses do not count.
    void letProgramSend()
    {
        _sourceWaits = true;
    }

    bool write(scope const(ubyte)[] bytes)
    {
        _sourceWaits = false;
        scope (exit)
            _sourceWaits = true;
        if (engine.hasPending && !flushInTime())
            return false;
        if (engine.waitsForContinue)
        {
            awaitContinue();
            if (isInterrupted)
                return failed(ClientError(HttpError(HttpErrorKind.cancelled, HttpPhase.sendBody, engine.processed)));
        }
        if (engine.isBodyStopped || _sendFailed || bytes.length == 0)
            return _failure.kind == HttpErrorKind.none;
        // The engine borrows the bytes until they are sent, which is before the return.
        auto taken = engine.sendData(lent(bytes));
        if (taken.hasError)
            return failed(ClientError(taken.error));
        return flushInTime();
    }

    bool finishWriting()
    {
        _sourceWaits = false;
        if (engine.isBodyStopped || _sendFailed)
            return _failure.kind == HttpErrorKind.none;
        auto taken = engine.finish;
        if (taken.hasError)
            return failed(ClientError(taken.error));
        scope (exit)
            _sentAt = now;
        return flushInTime();
    }

    private bool flushInTime()
    {
        cast(void) wait(Waits.upload, () => flush());
        return _failure.kind == HttpErrorKind.none;
    }

    // Sends what the engine has. False if it was interrupted; a broken transport
    // is not a failure yet, because the response may have come before.
    private bool flush()
    {
        while (engine.hasPending && !_sendFailed)
        {
            const(ubyte)[][3] slices;
            size_t count, bytes;
            foreach (slice; engine.pending[])
            {
                if (bytes == sendStep)
                    break;
                const n = slice.length < sendStep - bytes ? slice.length : sendStep - bytes;
                slices[count++] = (() @trusted => slice[0 .. n])(); // stays until it is sent
                bytes += n;
            }
            auto sent = stream.sendAll(slices[0 .. count]);
            if (!sent.hasError) // of a step that took part there is no telling when
                _progressAt = now;
            // The engine may have given the rest up meanwhile.
            if (engine.hasPending)
                engine.sent(sent.accepted);
            if (!sent.hasError)
                continue;
            if (sent.status.error.kind == ErrorKind.cancelled)
                return false;
            _sendFailed = true;
            _sendError = sent.status.error;
            _sentAt = now;
        }
        return true;
    }

    // ── receiving ───────────────────────────────────────────────────────────

    /// Receives up to the final head.
    bool receiveHead()
    {
        while (!_headReceived)
        {
            const got = step(Waits.head);
            switch (got.event)
            {
                case Http1Event.head:
                    _headReceived = true;
                    goto case;
                case Http1Event.interim:
                    if (!engine.waitsForContinue && _continue.inUse)
                        _continue.release();
                    if (engine.isBodyStopped && _upload !is null)
                        _upload.cancel();
                    break;
                case Http1Event.failed:
                    return false;
                default:
                    return failed(ClientError(HttpError(HttpErrorKind.truncated, HttpPhase.receiveHead,
                        engine.processed, rule: "the connection ended before a response")));
            }
        }
        return true;
    }

    /// The next piece of the response's body; empty at its end.
    const(ubyte)[] read() return
    {
        while (!_isOver && _failure.kind == HttpErrorKind.none)
        {
            const got = step(Waits.body_);
            switch (got.event)
            {
                case Http1Event.data:
                    return (() @trusted => got.data)(); // in `_input`, until the next call
                case Http1Event.trailers:
                    break;
                case Http1Event.failed:
                    return null;
                default:
                    _isOver = true;
            }
        }
        return null;
    }

    bool isOver() const => _isOver;

    // One event of the engine that is not `needInput`.
    private Received step(Waits what)
    {
        for (;;)
        {
            if (_failure.kind != HttpErrorKind.none)
                return Received(Http1Event.failed);
            auto got = (() @trusted => engine.receive(_input[][_used .. $]))();
            _used += got.consumed;
            if (got.event == Http1Event.failed)
            {
                cast(void) failed(ClientError(engine.error));
                return got;
            }
            if (got.event != Http1Event.needInput)
                return got;
            bool ended;
            if (!fill(what, ended))
                return Received(Http1Event.failed);
            if (ended)
                return Received(endOfInput());
        }
    }

    private bool fill(Waits what, out bool ended)
    {
        _input.dropFront(_used);
        _used = 0;
        const limit = client.config.limits.receiveBuffer;
        if (_input.length == limit)
            return failed(ClientError(HttpError(HttpErrorKind.limit, HttpPhase.none, engine.processed,
                HttpLimit.receiveBuffer)));
        if (!_input.reserve(limit - _input.length))
            return failed(ClientError(HttpError(HttpErrorKind.outOfMemory, HttpPhase.receiveHead, engine.processed)));
        uint n;
        bool failed_;
        const done = wait(what, () {
            auto got = stream.recvInto(_input.spare[0 .. limit - _input.length]);
            if (got.hasError)
            {
                if (got.error.kind == ErrorKind.cancelled)
                    return false;
                failed_ = true;
                _receiveError = got.error;
                return true;
            }
            n = got.value;
            return true;
        });
        if (!done)
            return false;
        if (n != 0)
            _progressAt = now;
        _input.extend(n);
        ended = n == 0;
        _inOrder = !failed_;
        return true;
    }

    private Http1Event endOfInput()
    {
        const event = engine.transportEnded(_inOrder);
        if (event != Http1Event.failed)
            return event;
        auto error = ClientError(engine.error, _inOrder ? _sendError : _receiveError, stream.tlsError);
        if (!_inOrder && !stream.isTruncated)
        {
            import sparkles.tls.errors : TlsErrorKind;

            const ofTls = error.tls.kind != TlsErrorKind.none;
            error.http.kind = ofTls ? HttpErrorKind.tls : HttpErrorKind.reset;
            error.http.rule = ofTls ? "the encrypted connection failed" : "the connection broke";
            error.http.code = ofTls ? 0 : _receiveError.code;
        }
        cast(void) failed(error);
        return event;
    }

    /// Hands the connection over, with what came behind the head (HC39).
    HttpConnection!(N, X) takeConnection()
    in (engine.theirs == SideState.handedOver)
    {
        _input.dropFront(_used);
        _used = 0;
        return HttpConnection!(N, X)(move(stream), move(_input));
    }

    // ── time ────────────────────────────────────────────────────────────────

    /*
    Does `op` on the fiber of the caller, which takes no longer than section 4 of
    the client's specification allows. `op` returns false when it was interrupted.
    Returns false when the exchange has failed.
    */
    private bool wait(Op)(Waits what, scope Op op)
    {
        const since = now;
        for (;;)
        {
            const at = now;
            const until = deadline(what, since);
            if (until <= at)
                return timedOut(what);
            // Another fiber may change the deadline, and never to an earlier one
            // than in the shorter of the two times from now.
            Duration limit = _headTime < _bodyIdleTime ? _headTime : _bodyIdleTime;
            if (until - at < limit)
                limit = until - at;
            bool finished;
            cast(void) withDeadline!((ref sc) {
                if (what != Waits.upload)
                    _waiting = (() @trusted => &sc)();
                scope (exit)
                    if (what != Waits.upload)
                        _waiting = null;
                finished = op();
            })(*client.exec, limit);
            if (_failure.kind != HttpErrorKind.none)
                return false;
            if (finished)
                return true;
            if (isInterrupted)
                return failed(ClientError(HttpError(HttpErrorKind.cancelled, phaseOf(what), engine.processed)));
        }
    }

    private MonoTime deadline(Waits what, MonoTime since) const
    {
        MonoTime until = MonoTime.max;
        if (what == Waits.head && _sentAt != MonoTime.max)
            until = _sentAt + _headTime;
        else if (what == Waits.body_ || !_sourceWaits)
            until = (_progressAt > since ? _progressAt : since) + _bodyIdleTime;
        return until < _totalUntil ? until : _totalUntil;
    }

    private static HttpPhase phaseOf(Waits what)
        => what == Waits.head ? HttpPhase.receiveHead : what == Waits.body_ ? HttpPhase.receiveBody
            : HttpPhase.sendBody;

    private bool timedOut(Waits what)
    {
        auto error = HttpError(HttpErrorKind.timeout, phaseOf(what), engine.processed);
        if (_totalUntil <= now)
            error.rule = "the exchange took too long";
        else if (what == Waits.head && _sentAt != MonoTime.max)
        {
            error.limit = HttpLimit.headTime;
            error.rule = "no response in time";
        }
        else
        {
            error.limit = HttpLimit.bodyIdleTime;
            error.rule = "no progress in time";
        }
        return failed(ClientError(error));
    }

    // Records the first failure. Always false.
    private bool failed(ClientError error)
    {
        if (_failure.kind != HttpErrorKind.none)
            return false;
        _failure = error;
        engine.fail(error.kind, error.rule);
        if (_upload !is null)
            _upload.cancel();
        return false;
    }
}

/// Makes a connected stream ready: nothing for `http`, a handshake for `https`.
private struct Ready(C)
{
    C* client;
    const(PeerName)* name;
    ushort port;
    bool isSecure;

    private alias Stream = Exchange!C.Stream;

    Expected!(Stream, TlsFailure, NoGcHook) opCall(C.Net.Stream plain)
    {
        if (!isSecure)
            return ok!(TlsFailure, NoGcHook)(Stream(move(plain)));
        TlsConnectOptions options = {sessions: (() @trusted => &client.sessions)(), service: port, at: client.config.certificateTime};
        auto made = connectTls(*client.exec, move(plain), client.tls, *name, options);
        if (made.hasError)
            return err!(Stream, NoGcHook)(made.error);
        return ok!(TlsFailure, NoGcHook)(Stream(move(made.value)));
    }
}

private IoError ioErrorOf(E)(E error)
{
    static if (is(E : IoError))
        return error;
    else
        return IoError.init;
}

// A literal IPv6 address of a URL has brackets, and the connector takes none.
private const(char)[] unbracketed(return scope const(char)[] host) @safe pure nothrow @nogc
    => host.length > 2 && host[0] == '[' ? host[1 .. $ - 1] : host;

// For a caller that waits until the bytes are not used any more.
private const(ubyte)[] lent(scope const(ubyte)[] bytes) @trusted pure nothrow @nogc
    => (cast(const(ubyte)*) cast(size_t) bytes.ptr)[0 .. bytes.length];
