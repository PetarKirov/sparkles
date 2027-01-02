/**
An HTTP client for fibers (`docs/specs/http/client.md`).

    withHttpClient!((ref client) {
        auto got = client.get("https://example.org/packages.json");
        if (got.hasError)
            return report(got.error);
        for (;;)
        {
            auto piece = got.value.read();
            if (piece.hasError)
                return report(piece.error);
            if (piece.value.length == 0)
                break;
            consume(piece.value);
        }
    })(sched);

Connections are kept and used again. Redirects, proxies and repetitions after a refusal
are options of the $(REF ClientConfig, sparkles,http,config).
*/
module sparkles.http.client;

import core.lifetime : emplace, move;
import core.time : Duration, MonoTime;

import sparkles.base.expected : Expected;
import sparkles.base.memory_source : MemorySource, SourcedArray;

import sparkles.event_horizon.capability : hasCaps, hasDeadlineTimer, isFiberExecutor;
import sparkles.event_horizon.cause : Cause;
import sparkles.event_horizon.clock : timeUntil;
import sparkles.event_horizon.connector : AnyAddress;
import sparkles.event_horizon.errors : NoGcHook;
import sparkles.event_horizon.scope_ : checkCancellation, Scope, withDeadline, withScope;

import sparkles.http.body_source : isBodySource;
import sparkles.http.chain : Chain, NoSource, Until;
import sparkles.http.errors : HttpError, HttpErrorKind, HttpLimit, HttpPhase, Processed;
import sparkles.http.exchange : Exchange;
import sparkles.http.failure : unsent;
import sparkles.http.fields : Fields;
import sparkles.http.http1 : BodySize;
import sparkles.http.loop_memory : LoopMemory;
import sparkles.http.observe : AttemptSeen;
import sparkles.http.pool : Pool;
import sparkles.http.redirect : isRedirect;
import sparkles.http.signal : Signal;
import sparkles.http.stream : HttpConnection;
import sparkles.http.url : Origin, parseUrl, Url;

import sparkles.tls.config : TlsClientConfig;
import sparkles.tls.sessions : TlsSessionStore;

public import sparkles.http.config;
public import sparkles.http.exchange : RequestBody;
public import sparkles.http.failure : clientErr, ClientError, clientOk, ClientResult;
public import sparkles.http.observe : NoObserver;
public import sparkles.http.redirect : RedirectStop;
public import sparkles.http.timings : AttemptEnd, Attempts, HttpVersion, Timings;

/**
Creates a client, calls `fn` with it, and returns what it returned. When this
returns, every connection of the client is closed and no fiber of it runs (HC1).

Params:
    exec = the executor of the calling fiber
    env = a row with the capabilities `net`, `clock` and `resolver`
    config = what the requests have in common
    filter = sees every address before a connection is made to it (HC32)
    observer = is told what the client does; see `sparkles.http.observe` (HC37)
*/
template withHttpClient(alias fn)
{
    auto withHttpClient(X, Env, Filter = AnyAddress, Observer = NoObserver)(ref X exec, ref Env env,
        ClientConfig config = ClientConfig.init, Filter filter = Filter.init, Observer observer = Observer.init)
    if (isFiberExecutor!X && hasDeadlineTimer!X && hasCaps!(Env, "net", "clock", "resolver"))
    {
        alias Client = HttpClient!(X, Env, Filter, Observer);
        alias T = typeof(fn(*cast(Client*) null));
        static if (is(T == Expected!(U, ClientError, NoGcHook), U))
            alias Result = T;
        else
            alias Result = ClientResult!T;

        Client client;
        client.exec = (() @trusted => &exec)();
        client.env = (() @trusted => &env)();
        client.filter = move(filter);
        client.observer = move(observer);
        const wrong = client.start(config);
        if (wrong.kind != HttpErrorKind.none)
            return Result.init.ofError(wrong);
        scope (failure)
            client.endAfterDefect();
        auto outcome = withScope!((ref sc) {
            client.scope_ = (() @trusted => &sc)();
            return fn(client);
        })(exec);
        assert(client.exchanges == 0 || outcome.hasError, "a response outlived its client");
        if (!outcome.hasError)
            client.pool.stop();
        if (outcome.hasError)
        {
            // Nothing of the client fails its scope, so this is a defect.
            auto defect = outcome.error.defect;
            static if (is(typeof(() nothrow { cast(void) fn(client); })))
                throw (() @trusted => cast(Error) defect)();
            else
                throw defect;
        }
        static if (is(Result == T))
            return move(outcome.value);
        else static if (is(T == void))
            return clientOk();
        else
            return clientOk(move(outcome.value));
    }

    /// ditto, on the network and with the names of the system
    auto withHttpClient(X)(ref X exec, ClientConfig config = ClientConfig.init)
    if (is(typeof(systemRow(exec))))
    {
        auto env = systemRow(exec);
        return .withHttpClient!fn(exec, env, config);
    }
}

// A result that is a failure.
private R ofError(R)(R, in ClientError error)
{
    import sparkles.base.expected : err;

    static if (is(R == Expected!(T, ClientError, NoGcHook), T))
        return err!(T, NoGcHook)(ClientError(error.http, error.io, error.tls, error.attempts));
}

/// The network, clock and resolver of the operating system, on the loop `sched`.
auto systemRow(X)(ref X sched) @trusted
{
    import sparkles.event_horizon.live_shared : liveEnv;
    import sparkles.event_horizon.system_resolver : SystemResolver;

    return liveEnv(&sched).withCap(SystemResolver());
}

/// A client. It belongs to the loop and the scope that made it.
struct HttpClient(X, Env_, Filter, Observer_ = NoObserver)
{
    @disable this(this);

    alias Exec = X; ///
    alias Env = Env_; ///
    alias Observer = Observer_; ///
    alias Net = typeof(Env_.init.cap!"net"()); ///

    package
    {
        LoopMemory loopMemory; // the first, so that it ends last
        X* exec;
        Env* env;
        Scope!X* scope_;
        ClientConfig config;
        Filter filter;
        Observer observer;
        SourcedArray!Origin routeOrigins, credentialOrigins; // of the configuration, in its order
        Pool!HttpClient pool;
        TlsClientConfig tls; // made when it is needed first
        TlsSessionStore sessions;
        uint exchanges;   // that exist
        ulong requests;   // that were made
        Signal tidying;   // somebody has something for `tidy`
        bool isTidied, tidyRests;
        uint randomState; // 0 before the first use
        alias Ex = Exchange!HttpClient;
    }

    alias Response = .Response!HttpClient; ///

    // For libraries that go on with a connection after an upgrade.

    /// What runs the fibers of this client.
    ref Exec executor() return scope @trusted => *exec;
    /// Its network, clock and resolver.
    ref Env environment() return scope @trusted => *env;
    /// The scope that ends with the client.
    ref Scope!X lifetime() return scope @trusted => *scope_;
    /// Where its memory comes from.
    MemorySource memory() @trusted => (cast(LoopMemory*) cast(size_t) &loopMemory).source; // it does not move

    /// The connections that it has, those included that an upgrade handed out.
    uint connections() const => pool.open;

    // ── for the other modules of the client ─────────────────────────────────

    package MonoTime now()() => env.cap!"clock".now;

    // HX16: what is wrong with a configuration, or an error of the kind `none`.
    private ClientError start(ClientConfig wanted)
    {
        static ClientError wrong(string rule, HttpLimit limit = HttpLimit.none)
        {
            auto error = unsent(HttpErrorKind.invalidRequest, rule);
            error.http.limit = limit;
            return error;
        }

        config = wanted;
        // In place: blocks point to where it is.
        (() @trusted { emplace(&loopMemory, config.memory); })();
        pool.start((() @trusted => &this)());
        const limit = config.limits.firstInvalid;
        if (limit != HttpLimit.none)
            return wrong("a limit of the client is out of its range", limit);
        if (config.followRedirects > mostRedirects)
            return wrong("a client does not follow so many redirects", HttpLimit.redirects);
        if (!config.retry.isValid)
            return wrong("the policy for repeating is out of its range");
        if (is(Filter == PublicAddressesOnly) && config.proxies !is null && config.proxies.isSet)
            return wrong("behind a proxy the addresses of the origins are not known");

        static bool read(ref SourcedArray!Origin to, scope const(char)[] url, MemorySource memory)
        {
            auto named = parseUrl(url, memory);
            return !named.hasError && to.put(named.value.origin);
        }

        (() @trusted { emplace(&routeOrigins, memory); emplace(&credentialOrigins, memory); })();
        foreach (ref route; config.unixRoutes)
            if (route.path.length == 0 || !read(routeOrigins, route.origin, memory))
                return wrong("a route names no origin or no path");
        foreach (ref credential; config.authorizations)
        {
            if (!read(credentialOrigins, credential.origin, memory))
                return wrong("a credential names no origin");
            auto fields = Fields(memory);
            if (fields.add(credential.field, credential.value, true).hasError)
                return wrong("a credential is no field");
        }
        return ClientError.init;
    }

    // The program may still have what it took from the client: then that is never freed.
    private void endAfterDefect()()
    {
        if (exchanges == 0 && pool.isOver)
            pool.stop();
    }

    // Starts the fiber that tidies up. False if there is none to be had.
    package bool tidies()()
    {
        if (!isTidied)
            isTidied = scope_.trySpawnDaemon((() @trusted => &tidy)());
        return isTidied;
    }

    private void tidy()
    {
        while (!checkCancellation(*exec).hasError)
        {
            pool.settle();
            loopMemory.now = now;
            const due = loopMemory.trim();
            tidyRests = due == MonoTime.max;
            if (tidyRests)
                cast(void) tidying.wait(*exec);
            else
                cast(void) withDeadline!((ref sc) => tidying.wait(*exec).hasError)(*exec,
                    timeUntil(due, loopMemory.now));
        }
    }

    // Before memory is given back.
    package void touch()()
    {
        loopMemory.now = now;
        if (!tidyRests)
            return;
        tidyRests = false;
        tidying.tell();
    }

    package uint random()()
    {
        import sparkles.base.random : fillSecureRandom;

        if (randomState == 0)
        {
            ubyte[4] seed;
            cast(void) fillSecureRandom(seed[]);
            randomState = seed[0] | seed[1] << 8 | seed[2] << 16 | seed[3] << 24 | 1;
        }
        randomState ^= randomState << 13;
        randomState ^= randomState >> 17;
        randomState ^= randomState << 5;
        return randomState;
    }

    // HC37.
    package void observe(string name, A...)(auto ref A args)
    {
        static if (__traits(hasMember, Observer, name))
            __traits(getMember, observer, name)(args);
    }

    package void observeEnd()(Ex* ex)
    {
        static if (!is(Observer == NoObserver))
        {
            const last = AttemptSeen(ex.number, ex.attempts.count, ex.timings.headReceived == Timings.never
                ? 0 : ex.engine.status, ex.failure.kind, (() @trusted => &ex.timings)());
            observe!"attemptEnded"(last);
            if (ex.isLast)
                observe!"requestEnded"(last);
        }
    }

    // ── requests ────────────────────────────────────────────────────────────

    /// Sends a `GET` and returns when the head of the response is there.
    ClientResult!Response get()(in char[] url) return
    {
        Request request;
        request.url = url;
        return send(request);
    }

    /**
    Sends a request without a body, and returns when the final head has arrived. A
    response with any status is a success (HC6).
    */
    ClientResult!Response send()(in Request request) return
    {
        ClientError why;
        auto ex = call(request, BodySize.none, cast(NoSource*) null, Until.response, null, why);
        return ex is null ? clientErr!Response(why) : clientOk(Response(ex));
    }

    /**
    Sends a request with the body that `source` gives. If the response comes first,
    sending goes on until the source ends, the server refuses the rest, or the
    response is dropped (HC3). The client borrows the source for as long.
    */
    ClientResult!Response send(Source)(in Request request, return ref Source source) return @trusted
    if (isBodySource!Source)
    {
        // What is trusted here is only that the response does not outlive the source,
        // which the parameter's `return` promises; this call, which never happens,
        // has the compiler infer everything else.
        if (false)
            cast(void) source.next;
        return sendFrom(request, &source);
    }

    private ClientResult!Response sendFrom(Source)(in Request request, Source* source)
    {
        ClientError why;
        auto ex = call(request, source.length, source, Until.response, null, why);
        return ex is null ? clientErr!Response(why) : clientOk(Response(ex));
    }

    /**
    Begins an exchange in which the program writes the body itself, `size` bytes of
    it (HC4). The head is sent with the first piece. Once that has happened nothing is
    sent again, so that a redirect is returned.
    */
    ClientResult!(OpenExchange!HttpClient) open()(in Request request, BodySize size) return
    {
        ClientError why;
        auto ex = call(request, size, cast(NoSource*) null, Until.connection, null, why);
        return ex is null ? clientErr!(OpenExchange!HttpClient)(why)
            : clientOk(OpenExchange!HttpClient(Response(ex)));
    }

    /**
    Asks the server to change to `protocol` (HC39). The result has either the
    connection or the response of a server that did not.
    */
    ClientResult!(Upgrade!HttpClient) upgrade()(in Request request, in char[] protocol) return
    {
        if (protocol.length == 0)
            return clientErr!(Upgrade!HttpClient)(unsent(HttpErrorKind.invalidRequest, "no protocol to change to"));
        ClientError why;
        auto ex = call(request, BodySize.none, cast(NoSource*) null, Until.response, protocol, why);
        return ex is null ? clientErr!(Upgrade!HttpClient)(why) : clientOk(Upgrade!HttpClient(Response(ex)));
    }

    private Ex* call(Source)(in Request request, BodySize size, Source* source, Until until,
        scope const(char)[] protocol, ref ClientError why)
    {
        auto chain = Chain!HttpClient((() @trusted => &this)(), request, size, protocol);
        return chain.run(source, until, why);
    }
}

/**
A response, whose head has arrived. It owns its exchange: dropping it ends what is left of
the exchange. The connection is used again if little of the body is left (HC5).
*/
struct Response(C)
{
    private Exchange!C* _ex;

    @disable this(this);

    package this(Exchange!C* ex)
    {
        _ex = ex;
    }

    private ref Exchange!C exchange() return scope @trusted => *_ex;

    ~this()
    {
        if (_ex !is null)
            _ex.dispose();
        _ex = null;
    }

    // Its client has gone without it.
    package void forget()
    {
        _ex = null;
    }

    /// The status, from 100 to 999.
    uint status() const => _ex.status;

    /// The URL of the request that was answered: after redirects the last one.
    ref const(Url) url() const return scope @trusted => _ex.url;

    /// HC27: why a redirect was not followed, if this is one and the client follows them.
    RedirectStop redirectStop() const => _ex.redirectStop;

    /// HC25: how often the request was tried, and why the earlier attempts failed.
    ref const(Attempts) attempts() const return scope @trusted => _ex.attempts;

    /// HC36: what the steps of the last attempt took.
    ref const(Timings) timings() const return scope @trusted => _ex.timings;

    /// The fields of the head, for as long as this response lives.
    ref const(Fields) fields() const return scope @trusted => _ex.engine.fields;

    /// The fields behind the body, once its end was read.
    ref const(Fields) trailers() const return scope @trusted => _ex.engine.trailers;

    /**
    The next piece of the body, valid until the next operation on this response, or
    an empty one at its proven end. After an error every call returns the same.
    */
    ClientResult!(const(ubyte)[]) read() return scope
    {
        // The exchange lives where this points to, and not in here.
        const(ubyte)[] piece = exchange.read;
        if (_ex.failure.kind != HttpErrorKind.none)
            return clientErr!(const(ubyte)[])(_ex.failure);
        return clientOk(piece);
    }

    /**
    Reads the rest of the body into `to`, an output range of bytes, and fails when it
    is longer than `maximum` (HC9). What was read before a failure is in `to`.
    */
    ClientResult!void readAll(Writer)(ref Writer to, ulong maximum)
    {
        import std.range.primitives : put;

        ulong all;
        for (;;)
        {
            const left = _ex.engine.bodyLeft;
            if (!isDecoded && left != ulong.max && left > maximum - all)
                return tooLong();
            auto piece = read();
            if (piece.hasError)
                return clientErr!void(piece.error);
            if (piece.value.length == 0)
                return clientOk();
            const rest = maximum - all;
            const fits = piece.value.length <= rest;
            put(to, fits ? piece.value : piece.value[0 .. cast(size_t) rest]);
            if (!fits)
                return tooLong();
            all += piece.value.length;
        }
    }

    private ClientResult!void tooLong()
        => clientErr!void(ClientError(HttpError(HttpErrorKind.limit, HttpPhase.receiveBody, Processed.yes,
            HttpLimit.decodedBody, rule: "the body is longer than the program reads"), attempts: _ex.attempts));

    /// HC34: whether the body is decoded. The head describes it as it was coded.
    bool isDecoded() const => _ex.isDecoded;

    /// What became of the request's body (HC3).
    RequestBody requestBody() const => _ex.requestBody;

    /// Waits until the rest of the request's body is sent, without reading.
    ClientResult!void finishRequest()
    {
        ClientError why;
        return _ex.finishUpload(why) ? clientOk() : clientErr!void(why);
    }
}

/**
An exchange in which the program writes the body. One fiber may write while another
one receives: only then can a server answer while it reads.
*/
struct OpenExchange(C)
{
    private Response!C _response;

    @disable this(this);

    package this(Response!C response)
    {
        _response = move(response);
    }

    /// Sends a piece. It is sent when this returns, or the server has refused the
    /// rest, which $(REF Response.requestBody) tells.
    ClientResult!void write(scope const(ubyte)[] bytes)
        => _response._ex.write(bytes) ? clientOk() : clientErr!void(_response._ex.failure);

    /// The body is complete.
    ClientResult!void finish()
        => _response._ex.finishWriting ? clientOk() : clientErr!void(_response._ex.failure);

    /// Waits for the head of the response.
    ClientResult!void receive()
    {
        if (!_response._ex.receiveHead)
            return clientErr!void(_response._ex.failure);
        if (_response._ex.client.config.followRedirects != 0 && isRedirect(_response.status))
            _response._ex.redirectStop = RedirectStop.bodyIsGone;
        return clientOk();
    }

    /// The response, after $(LREF receive).
    ref Response!C response() return => _response;
}

/// The answer to an offer of another protocol.
struct Upgrade(C)
{
    /// The head of the answer, whatever it says.
    Response!C response;

    @disable this(this);

    package this(Response!C response)
    {
        this.response = move(response);
    }

    /// Whether the server changed to the protocol.
    bool isAccepted() const => response.status == 101;

    /// Hands out the connection, once. The head stays with $(LREF response).
    HttpConnection!(C.Net, C.Exec) takeConnection()
    in (isAccepted)
        => response._ex.takeConnection;
}
