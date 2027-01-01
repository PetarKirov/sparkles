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

Every exchange has a connection of its own so far.
*/
module sparkles.http.client;

import core.lifetime : move;
import core.time : Duration;

import sparkles.base.expected : Expected;
import sparkles.base.memory_source : MemorySource;

import sparkles.event_horizon.address : isGloballyReachable, SockAddr;
import sparkles.event_horizon.capability : hasCaps, hasDeadlineTimer, isFiberExecutor;
import sparkles.event_horizon.cause : Cause;
import sparkles.event_horizon.connector : AnyAddress, ConnectOptions;
import sparkles.event_horizon.errors : IoError, NoGcHook;
import sparkles.event_horizon.scope_ : Scope, withScope;

import sparkles.http.body_source : isBodySource;
import sparkles.http.errors : HttpError, HttpErrorKind, HttpLimit, HttpPhase, Processed;
import sparkles.http.exchange : Exchange;
import sparkles.http.failure : unsent;
import sparkles.http.fields : Fields;
import sparkles.http.http1 : BodySize, RequestLine;
import sparkles.http.limits : ClientLimits;
import sparkles.http.stream : HttpConnection;
import sparkles.http.url : Origin, parseUrl;

import sparkles.tls.config : TlsClientConfig, TlsCredentials;
import sparkles.tls.sessions : TlsSessionStore;
import sparkles.tls.trust : TlsTrust;

public import sparkles.http.exchange : RequestBody;
public import sparkles.http.failure : clientErr, ClientError, clientOk, ClientResult;

/// HC40: the requests to one origin go to a Unix-domain socket.
struct UnixRoute
{
    const(char)[] origin; /// a URL, of which only the origin counts
    const(char)[] path;   /// of the socket
}

/// What all requests of a client have in common.
struct ClientConfig
{
    /// The limits, and with them the times for a head and for progress (HC20).
    ClientLimits limits;

    /// How connections are made. Its `race.deadline` is the time for connecting,
    /// the handshake included.
    ConnectOptions connect;

    /// Whose certificates are accepted. Left out, the system's authorities are.
    TlsTrust trust;

    /// What the client presents when a server asks who it is.
    TlsCredentials credentials;

    /// The time at which certificates have to be valid, in seconds since 1970; the
    /// system's clock is read if it is left out.
    long certificateTime = long.min;

    /// HC7. Null for none.
    const(char)[] userAgent = "sparkles-http";

    /// Origins that are reached through a file. The client borrows them.
    const(UnixRoute)[] unixRoutes;

    /// Where the memory comes from. TLS uses its library's.
    MemorySource memory;
}

/// Times of one request (HC20). Zero means the client's.
struct RequestTimes
{
    Duration connect;              /// resolution, connection and handshake
    Duration head;                 /// from the request's end to the response's head
    Duration bodyIdle;             /// without progress on a body
    Duration total = Duration.max; /// the exchange, up to the end of the response
}

/// What to ask for.
struct Request
{
    const(char)[] url;            ///
    const(char)[] method = "GET"; ///
    const(Fields)* fields;        /// more fields, or null
    const(char)[] unixSocket;     /// HC40: a path, or null
    bool expectsContinue;         /// H1C6: ask before the body is sent
    RequestTimes times;           ///
}

/// The filter of a client that only talks to the public internet (HC32).
struct PublicAddressesOnly
{
    ///
    bool opCall(in SockAddr address) const @safe pure nothrow @nogc => isGloballyReachable(address);
}

/**
Creates a client, calls `fn` with it, and returns what it returned. When this
returns, every connection of the client is closed and no fiber of it runs (HC1).

Params:
    exec = the executor of the calling fiber
    env = a row with the capabilities `net`, `clock` and `resolver`
    config = what the requests have in common
    filter = sees every address before a connection is made to it (HC32)
*/
template withHttpClient(alias fn)
{
    auto withHttpClient(X, Env, Filter = AnyAddress)(ref X exec, ref Env env, ClientConfig config = ClientConfig.init,
        Filter filter = Filter.init)
    if (isFiberExecutor!X && hasDeadlineTimer!X && hasCaps!(Env, "net", "clock", "resolver"))
    {
        alias Client = HttpClient!(X, Env, Filter);
        alias T = typeof(fn(*cast(Client*) null));
        static if (is(T == Expected!(U, ClientError, NoGcHook), U))
            alias Result = T;
        else
            alias Result = ClientResult!T;

        const wrong = config.limits.firstInvalid;
        if (wrong != HttpLimit.none)
        {
            auto error = unsent(HttpErrorKind.invalidRequest, "a limit of the client is out of its range");
            error.http.limit = wrong;
            return Result.init.ofError(error);
        }
        foreach (route; config.unixRoutes)
            if (parseUrl(route.origin, config.memory).hasError || route.path.length == 0)
                return Result.init.ofError(unsent(HttpErrorKind.invalidRequest,
                    "a route names no origin or no path"));

        Client client;
        client.exec = (() @trusted => &exec)();
        client.env = (() @trusted => &env)();
        client.config = config;
        client.filter = move(filter);
        auto outcome = withScope!((ref sc) {
            client.scope_ = (() @trusted => &sc)();
            return fn(client);
        })(exec);
        assert(client.exchanges == 0 || outcome.hasError, "a response outlived its client");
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
        return err!(T, NoGcHook)(ClientError(error.http, error.io, error.tls));
}

/// The network, clock and resolver of the operating system, on the loop `sched`.
auto systemRow(X)(ref X sched) @trusted
{
    import sparkles.event_horizon.live_shared : liveEnv;
    import sparkles.event_horizon.system_resolver : SystemResolver;

    return liveEnv(&sched).withCap(SystemResolver());
}

/// A client. It belongs to the loop and the scope that made it.
struct HttpClient(X, Env_, Filter)
{
    @disable this(this);

    alias Exec = X; ///
    alias Env = Env_; ///
    alias Net = typeof(Env_.init.cap!"net"()); ///

    package
    {
        X* exec;
        Env* env;
        Scope!X* scope_;
        ClientConfig config;
        Filter filter;
        TlsClientConfig tls; // made when it is needed first
        TlsSessionStore sessions;
        uint exchanges; // that exist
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
    MemorySource memory() => config.memory;

    /// Sends a `GET` and returns when the head of the response is there.
    ClientResult!Response get(in char[] url) return
    {
        Request request;
        request.url = url;
        return send(request);
    }

    /**
    Sends a request without a body, and returns when the final head has arrived. A
    response with any status is a success (HC6).
    */
    ClientResult!Response send(in Request request) return
    {
        auto ex = begin(request, BodySize.none);
        if (ex.hasError)
            return clientErr!Response(ex.error);
        auto response = Response(ex.value);
        if (!ex.value.sendHead || !ex.value.receiveHead)
            return clientErr!Response(ex.value.failure);
        return clientOk(move(response));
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
        auto ex = begin(request, source.length);
        if (ex.hasError)
            return clientErr!Response(ex.error);
        auto response = Response(ex.value);
        if (!ex.value.startUpload(source) || !ex.value.receiveHead)
            return clientErr!Response(ex.value.failure);
        return clientOk(move(response));
    }

    /**
    Begins an exchange in which the program writes the body itself, `size` bytes of
    it (HC4). The head is sent with the first piece.
    */
    ClientResult!(OpenExchange!HttpClient) open(in Request request, BodySize size) return
    {
        auto ex = begin(request, size);
        if (ex.hasError)
            return clientErr!(OpenExchange!HttpClient)(ex.error);
        ex.value.letProgramSend();
        return clientOk(OpenExchange!HttpClient(Response(ex.value)));
    }

    /**
    Asks the server to change to `protocol` (HC39). The result has either the
    connection or the response of a server that did not.
    */
    ClientResult!(Upgrade!HttpClient) upgrade(in Request request, in char[] protocol) return
    {
        auto ex = begin(request, BodySize.none, protocol);
        if (ex.hasError)
            return clientErr!(Upgrade!HttpClient)(ex.error);
        auto response = Response(ex.value);
        if (!ex.value.sendHead || !ex.value.receiveHead)
            return clientErr!(Upgrade!HttpClient)(ex.value.failure);
        return clientOk(Upgrade!HttpClient(move(response)));
    }

    // HC2, up to a connection on which the head can be sent.
    private ClientResult!(Ex*) begin(in Request request, BodySize size, scope const(char)[] protocol = null)
    {
        auto url = parseUrl(request.url, config.memory);
        if (url.hasError)
            return clientErr!(Ex*)(ClientError(url.error));
        auto ex = Ex.make((() @trusted => &this)());
        if (ex is null)
            return clientErr!(Ex*)(unsent(HttpErrorKind.outOfMemory, "no memory for an exchange"));
        static Duration chosen(Duration own, Duration common) => own == Duration.zero ? common : own;
        ex.url = move(url.value);
        ex.setTimes(chosen(request.times.head, config.limits.headTime),
            chosen(request.times.bodyIdle, config.limits.bodyIdleTime), request.times.total);
        const line = RequestLine(request.method, ex.url.target, expectsContinue: request.expectsContinue,
            closes: true, upgrade: protocol);
        if (ex.prepare(line, size, request.fields, config.userAgent)
            && ex.connect(request.unixSocket.length ? request.unixSocket : routeOf(ex.url.origin),
                chosen(request.times.connect, config.connect.race.deadline)))
            return clientOk(ex);
        ClientError why = ex.failure;
        ex.dispose();
        return clientErr!(Ex*)(why);
    }

    private const(char)[] routeOf(in Origin origin)
    {
        foreach (route; config.unixRoutes)
        {
            auto named = parseUrl(route.origin, config.memory);
            if (named.hasValue && named.value.origin == origin)
                return route.path;
        }
        return null;
    }
}

/**
A response, whose head has arrived. It owns its exchange: dropping it ends what is
left of the exchange and closes the connection (HC5).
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

    /// The status, from 100 to 999.
    uint status() const => _ex.engine.status;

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
            if (left != ulong.max && left > maximum - all)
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
            HttpLimit.decodedBody, rule: "the body is longer than the program reads")));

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
        => _response._ex.receiveHead ? clientOk() : clientErr!void(_response._ex.failure);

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
