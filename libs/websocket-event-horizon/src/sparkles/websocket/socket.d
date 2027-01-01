/**
A WebSocket for fibers (section 6 of `docs/specs/websocket/SPEC.md`). One fiber may
receive while others send.
*/
module sparkles.websocket.socket;

import core.lifetime : emplace, move;
import core.memory : GC;
import core.time : Duration, minutes, MonoTime, msecs, seconds;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.memory_source : MemorySource, SourcedArray;
import sparkles.base.random : fillSecureRandom;

import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.errors : ErrorKind, IoError, NoGcHook;
import sparkles.event_horizon.scope_ : checkCancellation, protect, Scope, withDeadline;

import sparkles.http.errors : HttpErrorKind;
import sparkles.http.failure : ClientError;
import sparkles.http.stream : HttpConnection;

import sparkles.websocket.engine : WsEngine, WsEvent, WsLimits, WsRole, WsType;
import sparkles.websocket.errors : WsCode, WsError, WsErrorKind;

/// WSC1: how long a side waits for the other one's goodbye and for the end.
private enum Duration closeTime = 1.seconds;

/// WSF5: how long a receiver waits for room for a pong before it reads on.
private enum Duration pongPatience = 10.msecs;

/// Why something failed, with what HTTP, TLS or the transport said about it.
struct WebSocketError
{
    WsError ws;
    alias ws this;
    ClientError cause; /// its `io` and `tls` also explain why a connection broke

    ///
    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;

        ws.toString(w);
        if (cause != ClientError.init)
        {
            put(w, "; ");
            cause.toString(w);
        }
    }
}

/// The result of an operation that can fail.
alias WebSocketResult(T) = Expected!(T, WebSocketError, NoGcHook);

/// ditto
WebSocketResult!T webSocketOk(T)(auto ref T value)
{
    import core.lifetime : forward;

    return ok!(WebSocketError, NoGcHook)(forward!value);
}

/// ditto
WebSocketResult!void webSocketOk() @safe pure nothrow @nogc => ok!(WebSocketError, NoGcHook)();

/// ditto
WebSocketResult!T webSocketErr(T)(in WebSocketError error)
    => err!(T, NoGcHook)(WebSocketError(error.ws, ClientError(error.cause.http, error.cause.io, error.cause.tls)));

/// What the two sides of a conversation have in common.
struct WebSocketLimits
{
    WsLimits engine; /// WSL2, WSL3, WSL5

    /// WSL4. Also the most that is read at once.
    uint receiveBuffer = 16 * 1024;

    /// WSL6: how long a frame may wait for room.
    Duration sendTime = 30.seconds;

    /// WSA5: after this much silence the other side is asked for a sign of life, and
    /// after as much again it counts as gone. `Duration.max` switches that off.
    Duration silence = 30.seconds;
}

/// What a message consists of, one after the other.
enum WebSocketPart : ubyte
{
    begin, /// a message of `type` begins
    data,  /// bytes of it; a character of a text may be cut
    end,   /// it is complete
}

/// ditto
struct WebSocketEvent
{
    WebSocketPart part;  ///
    WsType type;         ///
    const(ubyte)[] data; /// valid until the next operation that receives, or `close`
}

/// A whole message, valid until the next operation that receives, or `close`.
struct WebSocketMessage
{
    WsType type;         ///
    const(ubyte)[] data; ///

    /// The content of a text, which is UTF-8.
    const(char)[] text() const return scope @safe pure nothrow @nogc
    in (type == WsType.text)
        => cast(const(char)[]) data;
}

/**
A connection on which both sides send messages. Any fiber of its loop may send, and
one may receive at a time. It ends with its scope or the client it came from, and
dropping it closes the connection at once (WSA6).

`C` has the executor, the environment and the scope: a client of
`sparkles:http-event-horizon`.
*/
struct WebSocket(WsRole role, C)
{
    private Conversation!(role, C)* _it;

    @disable this(this);

    package this(Conversation!(role, C)* it)
    {
        _it = it;
    }

    ~this()
    {
        if (_it !is null)
            _it.dispose();
        _it = null;
    }

    /**
    Sends a message. It is with the system when this returns. Messages of several
    fibers go out whole, in the order in which the fibers asked (WSA3).

    When the caller is cancelled before a byte of the message has left, the
    conversation goes on. Otherwise it ends, because the other side could not read
    what follows.
    */
    WebSocketResult!void sendText(in char[] text) => _it.send(WsType.text, cast(const(ubyte)[]) text);
    /// ditto
    WebSocketResult!void sendBinary(in ubyte[] bytes) => _it.send(WsType.binary, bytes);

    /**
    The next part of a message. After the end of the conversation it fails, always in
    the same way: `closed` after a goodbye, `truncated` without one, and `failed` when
    the other side broke the protocol or a limit (WSC3).

    A cancelled call loses nothing: the next one goes on.
    */
    WebSocketResult!WebSocketEvent receive() return scope
    {
        WebSocketEvent event;
        WebSocketError why;
        if (_it.receivePart(event, why))
            return webSocketOk(held(event));
        return webSocketErr!WebSocketEvent(why);
    }

    /// The next message, or the rest of one that $(LREF receive) has begun. One that is
    /// longer than `maximum` ends the conversation (WSL1).
    WebSocketResult!WebSocketMessage receiveMessage(size_t maximum) return scope
    {
        WebSocketMessage message;
        WebSocketError why;
        if (_it.receiveWhole(maximum, message, why))
            return webSocketOk(held(message));
        return webSocketErr!WebSocketMessage(why);
    }

    // The bytes live where `_it` points to, and not in here.
    private static T held(T)(scope T value) @trusted => *cast(T*)&value;

    /**
    Says goodbye, and waits at most a second for the answer and for the end of the
    connection (WSC1). Messages that arrive meanwhile are dropped. It fails as
    `truncated` when no answer came. Nothing happens if the conversation is over.
    */
    WebSocketResult!void close(WsCode code = WsCode.normal, in char[] reason = null) => _it.close(code, reason);

    /// Whether messages can still be sent.
    bool isOpen() const => !_it.engine.isClosing && !_it.isBroken;

    /// The code of the other side's goodbye, `none` if it gave none.
    WsCode closeCode() const => _it.engine.closeCode;

    /// The reason that came with it: words of the other side.
    const(char)[] closeReason() const return scope @trusted => _it.engine.closeReason;

    /// The index of the protocol that was agreed on, or the number of those offered.
    size_t protocol() const => _it.protocol;

    /// Whether the connection is encrypted.
    bool isSecure() const => _it.isSecure;
}

/// The state of a conversation. It stays where it is, because several fibers use it.
package struct Conversation(WsRole role, C)
{
    private alias X = C.Exec;
    private alias Connection = HttpConnection!(C.Net, X);

    @disable this(this);

    WsEngine!role engine;
    size_t protocol;
    bool isSecure;
    bool isBroken; // the transport is gone, or goes when nobody uses it
    private
    {
        ulong _maximum = ulong.max; // WSL1, of the message that is read whole
        X* _exec;
        C.Env* _env;
        Scope!X* _lifetime;
        MemorySource _memory;
        WebSocketLimits _limits;
        Connection _connection;

        SourcedArray!ubyte _input; // received; the first `_used` bytes are done with
        size_t _used;
        const(ubyte)[] _inPlace;      // all of the message so far, in `_input`
        SourcedArray!ubyte _gathered; // or here
        bool _isDelivered;            // the message is the program's until the next call

        Admission _sendTurn, _receiveTurn;
        Scope!X* _sending, _receiving; // those that wait for the transport
        bool _sendFailed, _isFinished;
        WebSocketError _why; // what the engine cannot know about the end

        bool _pumping;
        Admission _pumpEnd; // free while no fiber sends by itself

        bool _wasAsked;     // whether it lives, since anything came
        Duration _silentFor;
        MonoTime _minute, _closeUntil = MonoTime.max;
    }

    static Conversation* make(ref C client, in WebSocketLimits limits) @trusted
    {
        auto memory = client.memory;
        auto block = memory(null, Conversation.sizeof);
        if (block is null)
            return null;
        auto made = cast(Conversation*) block;
        emplace(made);
        // A stream of a test's network refers to memory of the collector.
        GC.addRange(block, Conversation.sizeof);
        emplace(&made.engine, limits.engine, memory);
        emplace(&made._input, memory);
        emplace(&made._gathered, memory);
        emplace(&made._sendTurn, 1);
        emplace(&made._receiveTurn, 1);
        emplace(&made._pumpEnd, 1);
        made._exec = &client.executor();
        made._env = &client.environment();
        made._lifetime = &client.lifetime();
        made._memory = memory;
        made._limits = limits;
        if (made._limits.receiveBuffer == 0)
            made._limits.receiveBuffer = 1;
        if (made._input.reserve(made._limits.receiveBuffer))
            return made;
        made.isBroken = true;
        made.dispose();
        return null;
    }

    /// Begins on `connection`.
    void start(Connection connection)
    {
        isSecure = connection.isSecure;
        _connection = move(connection);
        _minute = now;
    }

    /// Closes at once, and frees everything.
    void dispose()
    {
        cast(void) engine.transportEnded;
        letGo();
        if (_pumping)
            cast(void) protect!(() => _pumpEnd.acquire(*_exec))(*_exec);
        assert(_sendTurn.inUse == 0 && _receiveTurn.inUse == 0, "a WebSocket was dropped while a fiber uses it");
        auto memory = _memory;
        destroy!false(this);
        (() @trusted {
            GC.removeRange(&this);
            memory(&this, 0);
        })();
    }

    private MonoTime now() => _env.cap!"clock".now;
    private bool isInterrupted() => checkCancellation(*_exec).hasError;
    private bool hasEnded() const => engine.isClosing && engine.error.kind != WsErrorKind.none;

    // ── the end ─────────────────────────────────────────────────────────────

    // Why the conversation ended.
    private WebSocketError ending() const
    {
        auto error = WebSocketError(engine.error, ClientError(_why.cause.http, _why.cause.io, _why.cause.tls));
        if (error.ws.kind == WsErrorKind.truncated && _why.ws.rule.length)
            error.ws.rule = _why.ws.rule;
        return error;
    }

    private static WebSocketError cancelled() => WebSocketError(WsError(WsErrorKind.cancelled));

    // This side ends the conversation without a word, because none would arrive.
    private void breakOff(string rule)
    {
        if (!hasEnded)
            _why.ws.rule = rule;
        cast(void) engine.transportEnded;
        letGo();
    }

    // Drops the transport as soon as no fiber waits for it.
    private void letGo()
    {
        isBroken = true;
        if (_sending !is null)
            _sending.cancel();
        if (_receiving !is null)
            _receiving.cancel();
        if (_sending is null && _receiving is null)
            destroy(_connection);
    }

    // Does `op` on the transport for at most `limit`. `op` returns false when it was
    // interrupted, and so does this.
    private bool within(Op)(Duration limit, ref Scope!X* place, scope Op op)
    {
        bool finished;
        cast(void) withDeadline!((ref sc) {
            place = (() @trusted => &sc)();
            scope (exit)
                place = null;
            finished = op();
        })(*_exec, limit);
        if (isBroken)
            letGo();
        return finished;
    }

    // ── sending ─────────────────────────────────────────────────────────────

    WebSocketResult!void send(WsType type, scope const(ubyte)[] bytes)
    {
        if (_sendTurn.acquire(*_exec).hasError)
            return webSocketErr!void(cancelled);
        scope (exit)
            leaveSending();
        if (hasEnded)
            return webSocketErr!void(ending);
        if (_sendFailed)
            return webSocketErr!void(sendFailure);
        auto taken = engine.send(type, lent(bytes)); // not longer than this call
        if (taken.hasError)
            return webSocketErr!void(WebSocketError(taken.error));
        cast(void) flush();
        if (!engine.holdsPiece)
            return webSocketOk();
        if (isInterrupted)
        {
            if (!engine.takeBack)
                breakOff("the caller gave a message up in its middle");
            return webSocketErr!void(cancelled);
        }
        return webSocketErr!void(hasEnded ? ending : _sendFailed ? sendFailure
            : WebSocketError(WsError(WsErrorKind.invalidCall, rule: "the WebSocket is closed")));
    }

    private WebSocketError sendFailure() const
        => WebSocketError(WsError(WsErrorKind.truncated, rule: "the connection broke"),
            ClientError(_why.cause.http, _why.cause.io, _why.cause.tls));

    private void leaveSending()
    {
        _sendTurn.release();
        pumpIfNeeded();
    }

    // Sends all that the engine has, for the fiber that has the turn. False when that
    // fiber was interrupted, its patience has ended, or the transport is of no use.
    private bool flush(Duration patience = Duration.max)
    {
        while (engine.hasPending)
        {
            if (isBroken || _sendFailed)
                return false;
            static if (role == WsRole.client)
                if (engine.needsRandom && !addRandom())
                {
                    breakOff("the system gave no random bytes");
                    return false;
                }
            auto limit = _limits.sendTime;
            if (_closeUntil != MonoTime.max)
            {
                const left = _closeUntil - now;
                limit = left < limit ? left : limit;
            }
            const isPatient = limit <= patience;
            if (!isPatient)
                limit = patience;
            bool wasInterrupted;
            IoError why;
            if (limit > Duration.zero)
                cast(void) within(limit, _sending, () {
                    const(ubyte)[][2] slices;
                    size_t count;
                    foreach (slice; engine.pending[])
                        slices[count++] = (() @trusted => slice[])(); // stays until it is sent
                    auto sent = _connection.sendAll(slices[0 .. count]);
                    if (engine.hasPending) // an end may have dropped it
                        engine.sent(sent.accepted);
                    wasInterrupted = sent.hasError && sent.status.error.kind == ErrorKind.cancelled;
                    if (sent.hasError)
                        why = sent.status.error;
                    return true;
                });
            else
                wasInterrupted = true;
            if (isBroken)
                return false;
            if (!wasInterrupted && why == IoError.init)
                continue;
            if (!wasInterrupted)
            {
                // What the other side said before may still be read.
                _sendFailed = true;
                _why.cause.io = why;
                _why.cause.tls = _connection.tlsError;
                return false;
            }
            if (!isInterrupted && isPatient)
                breakOff("the other side took nothing for too long");
            return false;
        }
        return true;
    }

    static if (role == WsRole.client)
        private bool addRandom()
        {
            ubyte[256] bytes;
            auto wanted = bytes[0 .. engine.randomRoom];
            if (!fillSecureRandom(wanted))
                return false;
            engine.addRandom(wanted);
            return true;
        }

    // Every ping is answered while there is room. Without room the receiver reads on,
    // because the other side may wait for just that, and only the latest is answered.
    private void answerPing()
    {
        if (_pumping || _sendFailed || isBroken || !_sendTurn.tryAcquire)
            return;
        cast(void) flush(pongPatience);
        leaveSending();
    }

    // A pong, a ping or a goodbye goes out with what a sender is busy with. Without
    // one, a fiber sends it.
    private void pumpIfNeeded()
    {
        if (!engine.hasPending || _pumping || _sendTurn.inUse || _sendFailed || isBroken)
            return;
        cast(void) _pumpEnd.tryAcquire();
        _pumping = true;
        if (_lifetime.trySpawn((() @trusted => &pump)()))
            return;
        pump();
    }

    private void pump()
    {
        if (!_sendTurn.acquire(*_exec).hasError)
        {
            cast(void) flush();
            _sendTurn.release();
        }
        _pumping = false;
        _pumpEnd.release();
    }

    // ── receiving ───────────────────────────────────────────────────────────

    bool receivePart(out WebSocketEvent event, out WebSocketError why)
    {
        if (!beginReceiving(why))
            return false;
        scope (exit)
            _receiveTurn.release();
        WsEvent what;
        const(ubyte)[] data;
        if (!step(what, data, why))
            return false;
        event.type = engine.type;
        event.data = (() @trusted => data)();
        event.part = what == WsEvent.begin ? WebSocketPart.begin : what == WsEvent.data ? WebSocketPart.data
            : WebSocketPart.end;
        return true;
    }

    bool receiveWhole(size_t maximum, out WebSocketMessage message, out WebSocketError why)
    {
        if (!beginReceiving(why))
            return false;
        scope (exit)
            _receiveTurn.release();
        _maximum = maximum;
        scope (exit)
            _maximum = ulong.max;
        for (;;)
        {
            WsEvent what;
            const(ubyte)[] data;
            if (!step(what, data, why))
                return false;
            if (what == WsEvent.end)
            {
                _isDelivered = true;
                message.type = engine.type;
                message.data = (() @trusted => _gathered.length ? _gathered[] : _inPlace)();
                return true;
            }
            if (data.length == 0 || refuseLong(data.length))
                continue;
            if (_gathered.length == 0 && _inPlace.length == 0)
                _inPlace = (() @trusted => data)();
            else if (!gather() || !_gathered.put(data))
                engine.refuse(WsCode.internalError, "no memory for a message");
        }
    }

    // With `more` bytes and those that the frame still announces.
    private bool refuseLong(size_t more)
    {
        const ulong have = _gathered.length + _inPlace.length + more;
        if (have <= _maximum && engine.frameBytesLeft <= _maximum - have)
            return false;
        engine.refuse(WsCode.messageTooBig, "a message is longer than the program reads");
        return true;
    }

    private bool beginReceiving(out WebSocketError why)
    {
        if (_receiveTurn.acquire(*_exec).hasError)
        {
            why = cancelled;
            return false;
        }
        if (_isDelivered)
        {
            _isDelivered = false;
            _inPlace = null;
            _gathered.truncate(0);
        }
        return true;
    }

    // `_input` is about to be overwritten.
    private bool gather()
    {
        const done = _inPlace.length == 0 || _gathered.put(_inPlace);
        _inPlace = null;
        return done;
    }

    // The next event of a message, or why there is none.
    private bool step(out WsEvent what, out const(ubyte)[] data, out WebSocketError why)
    {
        for (;;)
        {
            auto got = (() @trusted => engine.receive(_input[][_used .. $]))();
            _used += got.consumed;
            final switch (got.event)
            {
                case WsEvent.begin:
                case WsEvent.data:
                case WsEvent.end:
                    what = got.event;
                    data = (() @trusted => got.data)();
                    return true;
                case WsEvent.ping:
                    answerPing();
                    break;
                case WsEvent.pong:
                    break;
                case WsEvent.needInput:
                    if (refuseLong(0) || fill())
                        break;
                    why = cancelled;
                    return false;
                case WsEvent.closed:
                case WsEvent.failed:
                case WsEvent.truncated:
                    finish();
                    why = ending;
                    return false;
            }
        }
    }

    // Waits for bytes, or for the end. False when the caller was interrupted.
    private bool fill()
    {
        if (!gather())
        {
            engine.refuse(WsCode.internalError, "no memory for a message");
            return true;
        }
        _input.truncate(0);
        _used = 0;
        for (;;)
        {
            const start = now;
            if (start - _minute >= 1.minutes)
            {
                engine.restoreBudget;
                _minute = start;
            }
            Duration limit = _limits.silence == Duration.max ? Duration.max : _limits.silence - _silentFor;
            if (_closeUntil != MonoTime.max && _closeUntil - start < limit)
                limit = _closeUntil - start;
            uint n;
            IoError error;
            const finished = limit > Duration.zero && receiveInto(limit, n, error);
            if (isBroken)
                return true;
            if (finished && n != 0)
            {
                _input.extend(n);
                _silentFor = Duration.zero;
                _wasAsked = false;
                return true;
            }
            if (finished)
            {
                _why.cause.io = error;
                _why.cause.tls = _connection.tlsError;
                cast(void) engine.transportEnded;
                return true;
            }
            const end = now;
            _silentFor += end - start;
            if (isInterrupted)
                return false;
            if (_closeUntil <= end)
            {
                breakOff("the other side did not answer the goodbye");
                return true;
            }
            if (_silentFor < _limits.silence)
                continue;
            _silentFor = Duration.zero;
            if (_wasAsked)
            {
                breakOff("the other side was silent for too long");
                return true;
            }
            _wasAsked = true;
            cast(void) engine.ping;
            pumpIfNeeded();
        }
    }

    // False when it was interrupted or the time was up.
    private bool receiveInto(Duration limit, out uint n, out IoError error)
    {
        uint got;
        IoError why;
        const finished = within(limit, _receiving, () {
            auto room = (() @trusted => _input.spare[0 .. _limits.receiveBuffer])();
            auto received = _connection.recvInto(room);
            if (received.hasError)
                why = received.error;
            else
                got = received.value;
            return !received.hasError || why.kind != ErrorKind.cancelled;
        });
        n = got;
        error = why;
        return finished;
    }

    // WSC1, after an ending was seen: sends what there is to say, lets the other side
    // close, and closes. If the caller is interrupted, a later call goes on.
    private void finish()
    {
        if (_isFinished || isBroken)
            return;
        if (_closeUntil == MonoTime.max)
            _closeUntil = now + closeTime;
        if (engine.error.kind != WsErrorKind.truncated)
        {
            bool isFree;
            const limit = _closeUntil - now;
            if (limit > Duration.zero)
                cast(void) withDeadline!((ref sc) { isFree = !_sendTurn.acquire(*_exec).hasError; })(*_exec, limit);
            if (isFree)
            {
                cast(void) flush();
                _sendTurn.release();
            }
            while (!isBroken)
            {
                const left = _closeUntil - now;
                uint n;
                IoError error;
                _input.truncate(0);
                _used = 0;
                if (left <= Duration.zero || !receiveInto(left, n, error) || n == 0)
                    break;
            }
            if (isInterrupted)
                return;
        }
        _isFinished = true;
        if (isBroken)
            return;
        if (_sending is null && !_sendFailed)
            _connection.close();
        letGo();
    }

    WebSocketResult!void close(WsCode code, scope const(char)[] reason)
    {
        if (isBroken)
            return webSocketOk();
        if (!engine.isClosing)
        {
            auto said = engine.close(code, reason);
            if (said.hasError)
                return webSocketErr!void(WebSocketError(said.error));
            _closeUntil = now + closeTime;
            pumpIfNeeded();
        }
        bool isFree;
        const left = _closeUntil == MonoTime.max ? closeTime : _closeUntil - now;
        if (left > Duration.zero)
            cast(void) withDeadline!((ref sc) { isFree = !_receiveTurn.acquire(*_exec).hasError; })(*_exec, left);
        if (!isFree)
        {
            if (isInterrupted)
                return webSocketErr!void(cancelled);
            breakOff("the other side did not answer the goodbye");
            return webSocketErr!void(ending);
        }
        scope (exit)
            _receiveTurn.release();
        WebSocketError why;
        WsEvent what;
        const(ubyte)[] data;
        while (step(what, data, why))
        {
        }
        return why.kind == WsErrorKind.closed ? webSocketOk() : webSocketErr!void(why);
    }
}

// The same bytes, for the time of a call that returns after the engine has let them go.
private const(ubyte)[] lent(scope const(ubyte)[] bytes) @trusted pure nothrow @nogc
    => (cast(const(ubyte)*) cast(size_t) bytes.ptr)[0 .. bytes.length];
