/**
The client for programs without an event loop (HC38 of `docs/specs/http/client.md`).

    auto client = BlockingClient.create();
    auto got = client.value.get("https://example.org/");
    foreach (piece; …) // got.value.read until it is empty

Each call runs an event loop until it has its result. Between two calls nothing runs:
connections stay open, and the next call finds out which of them have ended.
*/
module sparkles.http.blocking;

import core.lifetime : move;
import core.time : hours;

import sparkles.event_horizon.scope_ : checkCancellation;
import sparkles.event_horizon.sched : currentScheduler, onScheduler, Sched, SchedOptions;

import sparkles.http.body_source : isBodySource;
import sparkles.http.client;
import sparkles.http.errors : HttpErrorKind, HttpPhase;
import sparkles.http.failure : unsent;
import sparkles.http.fields : Fields;
import sparkles.http.signal : Signal;
import sparkles.http.url : Url;

private alias Row = typeof(systemRow(*cast(Sched*) null));

/**
A client that waits. It and its responses belong to the thread that created it.

It has every operation of $(REF HttpClient, sparkles,http,client) but `upgrade`: `get`,
`send`, and the others through $(LREF run).
*/
struct BlockingClient
{
    /// The client that does the work, as $(LREF run) hands it out.
    alias Client = HttpClient!(Sched, Row, PublicOrAny);

    private State* _state;

    @disable this(this);

    /**
    Creates a client with an event loop of its own. This allocates; the other operations
    do so only as `HttpClient` does. With `isPublicOnly` it talks to the public internet
    only (HC32).
    */
    static ClientResult!BlockingClient create(ClientConfig config = ClientConfig.init, bool isPublicOnly = false)
        @trusted nothrow
    {
        BlockingClient made;
        made._state = new State;
        const why = made._state.start(config, isPublicOnly);
        return why.kind == HttpErrorKind.none ? clientOk(move(made)) : clientErr!BlockingClient(why);
    }

    /// Closes the connections. Every response has to be dropped before.
    ~this() @safe nothrow @nogc
    {
        if (_state !is null)
            _state.stop();
        _state = null;
    }

    /// As those of $(REF HttpClient, sparkles,http,client).
    ClientResult!BlockingResponse get(in char[] url) @safe nothrow @nogc
    {
        Request request;
        request.url = url;
        return send(request);
    }

    /// ditto
    ClientResult!BlockingResponse send(in Request request) @safe nothrow @nogc
    {
        auto state = _state;
        ClientResult!(Client.Response) got = clientErr!(Client.Response)(ClientError.init);
        const why = state.run(() { got = state.client.send(request); });
        return finished(got, why);
    }

    /// ditto
    ClientResult!BlockingResponse send(Source)(in Request request, return ref Source source)
    if (isBodySource!Source)
    {
        if (false) // the attributes of the source are those of this call
            cast(void) source.next;
        auto state = _state;
        auto from = (() @trusted => &source)();
        ClientResult!(Client.Response) got = clientErr!(Client.Response)(ClientError.init);
        const why = state.run(() { got = state.client.send(request, *from); });
        return finished(got, why);
    }

    private ClientResult!BlockingResponse finished(ref ClientResult!(Client.Response) got, in ClientError why)
        @safe nothrow @nogc
    {
        if (why.kind != HttpErrorKind.none)
            return clientErr!BlockingResponse(why);
        if (got.hasError)
            return clientErr!BlockingResponse(got.error);
        return clientOk(BlockingResponse(_state, move(got.value)));
    }
}

/**
Calls `fn(ref client)` on a fiber of the loop, where all of `HttpClient` can be used,
and returns when that returns. What `fn` takes from the client ends with it, and what it
throws is thrown here.
*/
ClientResult!void run(alias fn)(ref BlockingClient client)
{
    if (false)
        fn(*client._state.client);
    auto state = client._state;
    const why = state.run(() { fn(*state.client); });
    static if (!is(typeof(() nothrow { fn(*state.client); })))
        state.rethrow();
    return why.kind == HttpErrorKind.none ? clientOk() : clientErr!void(why);
}


/// A response, as $(REF Response, sparkles,http,client) without what needs a loop. It must
/// not outlive its client.
struct BlockingResponse
{
    private alias Inner = BlockingClient.Client.Response;

    private State* _state;
    private Inner _inner;

    @disable this(this);

    /// Reads the rest of the body into `to` and fails when it is longer than `maximum`.
    ClientResult!void readAll(Writer)(ref Writer to, ulong maximum)
    {
        if (false)
            cast(void) _inner.readAll(to, maximum);
        auto done = clientOk();
        auto inner = innerPlace;
        auto into = (() @trusted => &to)();
        const why = _state.run(() { done = inner.readAll(*into, maximum); });
        static if (!is(typeof(() nothrow { cast(void) inner.readAll(*into, maximum); })))
            _state.rethrow();
        return why.kind == HttpErrorKind.none ? done : clientErr!void(why);
    }

@safe nothrow @nogc:
    private this(State* state, Inner inner)
    {
        _state = state;
        _inner = move(inner);
    }

    ~this() scope
    {
        if (_state is null)
            return;
        auto inner = innerPlace;
        // On a fiber of its own loop it goes as every response does.
        if (_state.isInside)
            return;
        // Without the client, which has failed then, there is nothing to give back.
        if (_state.run(() { destroy(*inner); }).kind != HttpErrorKind.none)
            inner.forget();
        _state = null;
    }

    // It does not move during an operation.
    private Inner* innerPlace() scope @trusted => cast(Inner*) cast(size_t) &_inner;

    ///
    uint status() const => _inner.status;
    ///
    ref const(Fields) fields() const return scope => _inner.fields;
    ///
    ref const(Fields) trailers() const return scope => _inner.trailers;
    ///
    ref const(Url) url() const return scope => _inner.url;
    ///
    RedirectStop redirectStop() const => _inner.redirectStop;
    ///
    ref const(Attempts) attempts() const return scope => _inner.attempts;
    ///
    ref const(Timings) timings() const return scope => _inner.timings;
    ///
    bool isDecoded() const => _inner.isDecoded;
    ///
    RequestBody requestBody() const => _inner.requestBody;

    /// The next piece of the body, valid until the next operation on this response, or an
    /// empty one at its proven end.
    ClientResult!(const(ubyte)[]) read()
    {
        auto got = clientErr!(const(ubyte)[])(ClientError.init);
        auto inner = innerPlace;
        const why = _state.run(() { got = inner.read; });
        return why.kind == HttpErrorKind.none ? got : clientErr!(const(ubyte)[])(why);
    }
}

/// The filter of a client that decides when it runs.
private struct PublicOrAny
{
    private bool _isPublicOnly;

    // LDC 1.42 takes `PublicOrAny(true)` for a call of `opCall`.
    this(bool isPublicOnly) @safe pure nothrow @nogc
    {
        _isPublicOnly = isPublicOnly;
    }

    bool opCall(in SockAddr address) const @safe pure nothrow @nogc
        => !_isPublicOnly || PublicAddressesOnly.init(address);
}

private import sparkles.event_horizon.address : SockAddr;

// The loop, and the fiber on which the client lives and every operation runs.
private struct State
{
    Sched sched;
    BlockingClient.Client* client; // on the stack of `host`
    private
    {
        ClientConfig _config;
        bool _isPublicOnly;
        ClientError _why;
        void delegate() _work;
        Signal _news;
        bool _isRunning, _isDone, _isLeaving, _isGone, _isBroken;
        const(void)* _thread;
        Throwable _thrown; // on the fiber of the client, for the caller's stack
    }

    @disable this(this);

    // Of each thread another one.
    private static const(void)* thisThread() @trusted nothrow @nogc
    {
        static ubyte place;
        return &place;
    }

    ClientError start(ClientConfig config, bool isPublicOnly) @trusted nothrow
    {
        import core.memory : GC;

        _config = config;
        _isPublicOnly = isPublicOnly;
        _thread = thisThread;
        if (onScheduler)
            return fromLoop;
        // A fiber for each connection, a few for making one, and for a request. All are
        // made here, where memory of the collector may still be taken (HC38).
        SchedOptions options = {maxFibers: config.limits.connections + 32};
        auto made = Sched.create(sched, options);
        if (made.hasError)
            return unsent(HttpErrorKind.connect, "no event loop", HttpPhase.request, made.error);
        if (sched.spawn(&host).hasError)
            return unsent(HttpErrorKind.outOfMemory, "no fiber for the client");
        GC.addRoot(&this);
        _isRunning = true;
        drive(state => state.client !is null || state._isGone);
        if (client is null)
            stop();
        rethrowError();
        return _isBroken ? broken : _why;
    }

    void stop() @trusted nothrow @nogc
    {
        import core.memory : GC;

        if (!_isRunning)
            return;
        _isRunning = false;
        assert(_thread is thisThread, "a blocking client was used on another thread");
        assert(!onScheduler, "a blocking client ends on the fiber of an event loop");
        _isLeaving = true;
        _news.tell();
        drive(state => state._isGone);
        // The fibers of the client ended with it; the last one has to return.
        drive(state => state.sched.liveFibers == 0);
        // What a broken loop has lent to the system stays where it is for ever.
        if (_isBroken)
            return;
        sched.destroy();
        GC.removeRoot(&this);
    }

    /// Whether this runs on a fiber of the client's own loop.
    bool isInside() scope @trusted nothrow @nogc => onScheduler && &currentScheduler() is &sched;

    /// Does `work` on the fiber of the client. What is wrong if it could not be done.
    ClientError run(scope void delegate() work) scope @trusted nothrow @nogc
    {
        assert(_thread is thisThread, "a blocking client was used on another thread");
        if (onScheduler)
            return fromLoop;
        if (_isBroken || _isGone)
            return broken;
        _work = cast(void delegate()) work; // it is done, or never will be, when this returns
        _isDone = false;
        _news.tell();
        drive(state => state._isDone || state._isGone);
        rethrowError();
        return _isDone ? ClientError.init : broken;
    }

    // Throws what the work has thrown. An `Error` also comes out of what is `nothrow`.
    void rethrow() @safe @nogc
    {
        if (auto thrown = _thrown)
        {
            _thrown = null;
            throw thrown;
        }
    }

    private void rethrowError() @trusted nothrow @nogc
    {
        if (auto error = cast(Error) _thrown)
        {
            _thrown = null;
            throw error;
        }
    }

    private void keep(Throwable thrown)
    {
        if (_thrown is null)
            _thrown = thrown;
    }

    private static ClientError fromLoop() @safe pure nothrow @nogc
        => unsent(HttpErrorKind.invalidRequest, "a blocking client would block the event loop that runs here");

    private static ClientError broken() @safe pure nothrow @nogc
        => unsent(HttpErrorKind.connect, "the event loop of the client has failed");

    // Runs the loop. What the fibers do is `nothrow @nogc` where the caller is, which the
    // loop cannot know.
    private void drive(scope bool function(const State*) @safe nothrow @nogc isOver) @system nothrow @nogc
    {
        auto tick = cast(bool delegate() nothrow @nogc) &turn;
        while (!_isBroken && !isOver(&this))
            if (!tick())
            {
                // No fiber will ever run again, so that none can use what was lent to it.
                _isBroken = true;
                return;
            }
    }

    private bool turn() => !sched.tick(1.hours).hasError;

    // Nothing may leave this fiber in another way than by its end: the loop could not go on.
    private void host()
    {
        try
            serve();
        catch (Throwable thrown)
            keep(thrown);
        _isGone = true;
    }

    private void serve()
    {
        auto row = systemRow(sched);
        auto ended = withHttpClient!((ref made) {
            client = (() @trusted => &made)();
            scope (exit)
                client = null;
            while (!_isLeaving && !_news.wait(sched).hasError)
                if (_work !is null)
                {
                    auto work = _work;
                    _work = null;
                    // After an `Error` the client ends: its fibers may use what was on the
                    // stack of `work`, and nothing says that this was cleaned up.
                    try
                        work();
                    catch (Exception thrown)
                        keep(thrown);
                    if (checkCancellation(sched).hasError)
                        return; // a fiber of the client has failed, and `_isGone` tells
                    _isDone = true;
                }
        })(sched, row, _config, PublicOrAny(_isPublicOnly));
        if (ended.hasError)
            _why = ended.error;
    }
}
