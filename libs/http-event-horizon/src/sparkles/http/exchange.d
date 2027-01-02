/**
One request and its response on a connection that the pool has lent: the driver that
connects the engine of `sparkles:http` with a stream and with time. The client's types
are handles to this one.
*/
module sparkles.http.exchange;

import core.lifetime : emplace, move;
import core.time : Duration, MonoTime, seconds;

import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.clock : timeUntil;
import sparkles.event_horizon.errors : ErrorKind, IoError;
import sparkles.event_horizon.scope_ : checkCancellation, protect, Scope, withDeadline, withScope;

import sparkles.http.decoding : DecodedBody;
import sparkles.http.errors : HttpError, HttpErrorKind, HttpLimit, HttpPhase, Processed;
import sparkles.http.failure : ClientError, unsent;
import sparkles.http.fields : Fields;
import sparkles.http.http1 : BodySize, Http1Client, Http1Event, Received, RequestLine;
import sparkles.http.pool : Link;
import sparkles.http.redirect : RedirectStop;
import sparkles.http.states : SideState;
import sparkles.http.stream : HttpConnection;
import sparkles.http.timings : Attempts, HttpVersion, Timings;
import sparkles.http.url : Url;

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

    @disable this(this);

    C* client;
    Link!C* link; /// of the pool, until `dispose`
    Url url;
    Timings timings;
    Attempts attempts;
    RedirectStop redirectStop;
    ulong number;  /// of the request, for the observer
    bool isLast;   /// the program has this one
    bool offersCodings; /// HC34: this client asked for them, and decodes
    private
    {
        bool _isHandedOver, _wasAsked;

        ClientError _failure; // once its kind is not `none`, nothing else happens
        IoError _receiveError;
        bool _inOrder; // the end of what is received
        IoError _sendError;   // sending has failed, and the response may still come
        bool _sendFailed;
        bool _headReceived, _isOver;
        DecodedBody _decoded;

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
        auto block = client.memory()(null, Exchange.sizeof);
        if (block is null)
            return null;
        auto made = emplace(cast(Exchange*) block);
        emplace(&made._uploadEnd, 1, 1);
        emplace(&made._continue, 1, 1);
        made.client = client;
        ++client.exchanges;
        return made;
    }

    uint status() const => link.engine.status;

    ref inout(Http1Client) engine() inout return scope => link.engine;

    /// Ends whatever still runs, gives the connection back, and frees the exchange.
    void dispose()
    {
        endUpload();
        client.observeEnd((() @trusted => &this)());
        client.touch();
        if (link !is null && _isHandedOver)
            client.pool.freeHead(link);
        else if (link !is null)
        {
            const isWhole = requestBody == RequestBody.sent && _failure.kind == HttpErrorKind.none;
            bool isOver, isDrainable;
            link.drainLeft = client.config.limits.drainBytes;
            if (isWhole && engine.theirs != SideState.handedOver)
                isDrainable = !link.skim(link.drainLeft, isOver);
            link.isRude = !(isWhole && _isOver);
            client.pool.giveBack(link, isOver, isDrainable);
        }
        auto memory = client.memory;
        --client.exchanges;
        destroy!false(this);
        (() @trusted => memory(&this, 0))();
    }

    ref const(ClientError) failure() const return => _failure;

    private MonoTime now() => client.now;

    // ── the request ─────────────────────────────────────────────────────────

    void setTimes(Duration head, Duration bodyIdle, MonoTime until)
    {
        _headTime = head;
        _bodyIdleTime = bodyIdle;
        _totalUntil = until;
    }

    /// Gives the head to the engine of the connection that it has now.
    bool begin(Link!C* link, in RequestLine line, BodySize size, scope ref const Fields fields,
        scope const(Fields)* more)
    {
        this.link = link;
        _progressAt = timings.obtained = now;
        timings.isReused = link.hasServed;
        timings.address = link.timings.address;
        if (!link.hasServed)
        {
            timings.resolved = link.timings.resolved;
            timings.connected = link.timings.connected;
            timings.secured = link.timings.secured;
        }
        auto made = engine.request(line, url.origin, size, fields, more);
        return made.hasError ? failed(ClientError(made.error)) : true;
    }

    /// Ends the exchange before it has a connection. Always false.
    bool fail(ClientError why) => failed(why);

    /// Whether any byte of an answer came, and whether the source of the body was asked.
    bool wasHeard() const => timings.firstByte != Timings.never;
    /// ditto
    bool wasAsked() const => _wasAsked;

    private bool isInterrupted() => checkCancellation(*client.exec).hasError;

    // ── sending ─────────────────────────────────────────────────────────────

    /// Sends a request without a body.
    bool sendHead()
    {
        cast(void) wait(Waits.upload, () => flush());
        if (_failure.kind != HttpErrorKind.none)
            return false;
        _sentAt = timings.bodySent = now;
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
        if (false)
            sendUpload!Source(); // whose attributes are those of this one
        (() @trusted {
            try
                sendUpload!Source();
            catch (Error error)
            {
                // It fails the scope of the client. Who waits for this fiber must go on.
                uploadEnded();
                throw error;
            }
        })();
        uploadEnded();
    }

    private void sendUpload(Source)()
    {
        if (!_abandoned)
            cast(void) withScope!((ref sc) {
                _upload = (() @trusted => &sc)();
                scope (exit)
                    _upload = null;
                upload(*(() @trusted => cast(Source*) _source)());
            })(*client.exec);
    }

    private void uploadEnded()
    {
        _upload = null;
        _uploading = _sourceWaits = false;
        _sentAt = now;
        if (requestBody == RequestBody.sent)
            timings.bodySent = _sentAt;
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
            _sourceWaits = _wasAsked = true;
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
                rule: "the rest of the body was not sent"), _sendError, attempts: attempts);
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
            _sentAt = timings.bodySent = now;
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
            auto sent = link.stream.sendAll(slices[0 .. count]);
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
            return true;
        }
        if (timings.headSent == Timings.never)
            timings.headSent = now;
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
                    timings.headReceived = now;
                    if (offersCodings && engine.bodyLeft != 0)
                        _decoded.begin(client.config.decoding, engine.fields, client.memory);
                    timings.answeredIn = engine.isHttp11 ? HttpVersion.http11 : HttpVersion.http10;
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
        if (!_decoded.isActive)
            return readCoded();
        while (_failure.kind == HttpErrorKind.none)
        {
            if (_decoded.needsInput)
            {
                auto coded = readCoded();
                if (_failure.kind != HttpErrorKind.none)
                    break;
                _decoded.give(lent(coded)); // it stays until the next one
            }
            ClientError why;
            auto piece = _decoded.step(why);
            if (why.kind != HttpErrorKind.none)
                cast(void) failed(why);
            else if (piece.length != 0 || _decoded.isOver)
                return piece;
        }
        return null;
    }

    /// Whether what $(LREF read) gives was decoded.
    bool isDecoded() const => _decoded.isActive;

    // As it was received.
    private const(ubyte)[] readCoded() return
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
                    timings.bodyReceived = now;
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
            auto got = (() @trusted => engine.receive(link.input[][link.used .. $]))();
            link.used += got.consumed;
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
        link.input.dropFront(link.used);
        link.used = 0;
        const limit = client.config.limits.receiveBuffer;
        if (link.input.length == limit)
            return failed(ClientError(HttpError(HttpErrorKind.limit, HttpPhase.none, engine.processed,
                HttpLimit.receiveBuffer)));
        if (!link.input.reserve(limit - link.input.length))
            return failed(ClientError(HttpError(HttpErrorKind.outOfMemory, HttpPhase.receiveHead, engine.processed)));
        uint n;
        bool failed_;
        const done = wait(what, () {
            auto got = link.stream.recvInto(link.input.spare[0 .. limit - link.input.length]);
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
        {
            _progressAt = now;
            if (timings.firstByte == Timings.never)
                timings.firstByte = _progressAt;
        }
        link.input.extend(n);
        ended = n == 0;
        _inOrder = !failed_;
        return true;
    }

    private Http1Event endOfInput()
    {
        const event = engine.transportEnded(_inOrder);
        if (event != Http1Event.failed)
            return event;
        auto error = ClientError(engine.error, _inOrder ? _sendError : _receiveError, link.stream.tlsError);
        if (!_inOrder && !link.stream.isTruncated)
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
        link.input.dropFront(link.used);
        link.used = 0;
        _isHandedOver = true;
        client.pool.handOver(link);
        return HttpConnection!(N, X)(move(link.stream), move(link.input), (() @trusted => &link.place.account)());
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
            const left = timeUntil(deadline(what, since), now);
            if (left == Duration.zero)
                return timedOut(what);
            // Another fiber may change the deadline, and never to an earlier one
            // than in the shorter of the two times from now.
            Duration limit = _headTime < _bodyIdleTime ? _headTime : _bodyIdleTime;
            if (left < limit)
                limit = left;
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
        error.attempts = attempts;
        _failure = error;
        if (link !is null)
            engine.fail(error.kind, error.rule);
        if (_upload !is null)
            _upload.cancel();
        return false;
    }
}

private IoError ioErrorOf(E)(E error)
{
    static if (is(E : IoError))
        return error;
    else
        return IoError.init;
}

// For a caller that waits until the bytes are not used any more.
private const(ubyte)[] lent(scope const(ubyte)[] bytes) @trusted pure nothrow @nogc
    => (cast(const(ubyte)*) cast(size_t) bytes.ptr)[0 .. bytes.length];
