/// Making a connection: names, addresses, the tunnel of a proxy, TLS, all in the time for
/// connecting (HC2, HC20, HC31, HC40 of `docs/specs/http/client.md`).
module sparkles.http.dial;

import core.lifetime : emplace, move;
import core.time : Duration, MonoTime;

import sparkles.base.expected : err, Expected, ok;
import sparkles.base.memory_source : SourcedArray;

import sparkles.event_horizon.address : SockAddr, unixSocket;
import sparkles.event_horizon.connect_racer : RacePhase;
import sparkles.event_horizon.connector : ConnectFailure, connectHost, ConnectOptions;
import sparkles.event_horizon.errors : ErrorKind, IoError, NoGcHook;
import sparkles.event_horizon.scope_ : checkCancellation, withDeadline;

import sparkles.http.errors : HttpError, HttpErrorKind, HttpPhase, Processed;
import sparkles.http.failure : ClientError, unsent;
import sparkles.http.fields : Fields;
import sparkles.http.http1 : BodySize, Http1Client, Http1Event, RequestLine, TargetForm;
import sparkles.http.pool : Link, Route;
import sparkles.http.stream : HttpStream;
import sparkles.http.timings : Timings;
import sparkles.http.url : Scheme;

import sparkles.tls.name : PeerName;
import sparkles.tls.stream : connectTls, TlsConnectOptions, TlsFailure;

/// Makes the connection of `link`, or says in `link.failure` why there is none.
package bool dial(C)(ref Link!C link)
{
    return Dial!C((() @trusted => &link)(), link.client).run();
}

private:

/// What is there at the end.
struct Made(C)
{
    HttpStream!(C.Net, C.Exec) stream;
    MonoTime connected, secured;
}

/// Why a connected stream could not be made ready.
struct Unready
{
    TlsFailure tls;
    HttpError http; // of the kind `none` unless the proxy is to blame
}

struct Dial(C)
{
    Link!C* link;
    C* client;

    bool run()
    {
        const start = client.now;
        const origin = (() @trusted => &link.place.origin)();
        PeerName name;
        const isSecure = origin.scheme == Scheme.https;
        if (isSecure)
        {
            auto parsed = PeerName.parse(origin.host.text);
            if (parsed.hasError)
            {
                auto error = unsent(HttpErrorKind.invalidRequest, "TLS cannot verify such a host");
                error.tls = parsed.error;
                return failed(error);
            }
            name = parsed.value;
            if (!prepareTls(link.dialTime))
                return false;
        }
        // No struct literal: LDC 1.42 takes that for a call of `opCall`.
        Ready!C ready = {client, link, (() @trusted => &name)(), isSecure, link.place.way == Route.Way.tunnel};
        const limit = start + link.dialTime - client.now;
        if (link.place.way == Route.Way.unix)
            return connectUnix(limit, ready);

        const to = link.place.proxy is null ? origin : (() @trusted => &link.place.proxy.origin)();
        ConnectOptions options = client.config.connect;
        options.race.deadline = limit;
        SeenBy!C seen = {client, (() @trusted => &link.timings)()};
        auto made = connectHost(*client.exec, client.env.cap!"net", client.env.cap!"resolver",
            client.env.cap!"clock", to.host.text, to.port, ready, seen, options);
        if (made.hasError)
            return failed(explain(made.error));
        finish(made.value);
        return true;
    }

    private void finish(ref Made!C made)
    {
        link.stream = move(made.stream);
        link.timings.connected = made.connected;
        link.timings.secured = made.secured;
        auto address = link.stream.peerAddress();
        if (!address.hasError)
            link.timings.address = address.value;
    }

    private bool connectUnix(Duration limit, ref Ready!C ready)
    {
        auto address = unixSocket(link.place.path[]);
        if (address.hasError)
            return failed(unsent(HttpErrorKind.invalidRequest, "this cannot be the path of a Unix-domain socket",
                HttpPhase.request, address.error));
        ConnectFailure!Unready why;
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
            finish(got.value);
            made = true;
        })(*client.exec, limit);
        if (made)
            return true;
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
            if (client.tls.isSet) // another connection was faster
                return;
            static immutable string[1] protocols = ["http/1.1"];
            auto made = TlsClientConfig.create(trust, protocols[], client.config.credentials);
            if (made.hasError)
            {
                error = unsent(HttpErrorKind.tls, "the configuration of TLS was refused", HttpPhase.connect);
                error.tls = made.error;
                return;
            }
            client.tls = made.value;
        })(*client.exec, limit);
        if (client.tls.isSet)
            return true;
        return failed(isInterrupted ? cancelledError() : error);
    }

    private bool isInterrupted() => checkCancellation(*client.exec).hasError;

    private static ClientError cancelledError()
        => unsent(HttpErrorKind.cancelled, "the client ended", HttpPhase.connect);

    private static bool wasCancelled(const ConnectFailure!Unready why)
    {
        if (!why.fromReady)
            return why.error.kind == ErrorKind.cancelled;
        return why.readyError.http.kind == HttpErrorKind.none && why.readyError.tls.ofTransport
            && why.readyError.tls.io.kind == ErrorKind.cancelled;
    }

    private ClientError explain(const ConnectFailure!Unready why)
    {
        if (isInterrupted)
            return cancelledError();
        ClientError error;
        if (why.fromReady && why.readyError.http.kind != HttpErrorKind.none)
            error.http = why.readyError.http;
        else if (why.fromReady && !why.readyError.tls.ofTransport)
        {
            error = unsent(HttpErrorKind.tls, "the handshake failed", HttpPhase.connect);
            error.tls = why.readyError.tls.tls;
        }
        else if (why.fromReady)
            error = unsent(HttpErrorKind.connect, link.place.way == Route.Way.tunnel
                ? "the connection broke before it was ready" : "the connection broke during the handshake",
                HttpPhase.connect);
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
            error.http = HttpError(HttpErrorKind.timeout, HttpPhase.connect, Processed.no);
            error.http.rule = "no connection in time";
        }
        error.io = why.fromReady ? why.readyError.tls.io : why.error;
        return error;
    }

    private bool failed(ClientError error)
    {
        link.failure = error;
        return false;
    }
}

/// The filter of the client, which also shows when the first address was known.
struct SeenBy(C)
{
    C* client;
    Timings* timings;

    bool opCall(in SockAddr address)
    {
        if (timings.resolved == Timings.never)
            timings.resolved = client.now;
        return client.filter(address);
    }
}

/// Makes a connected stream ready: a tunnel, if the way goes through one, then a handshake
/// for `https`.
struct Ready(C)
{
    C* client;
    Link!C* link;
    const(PeerName)* name;
    bool isSecure, hasTunnel;

    private alias Result = Expected!(Made!C, Unready, NoGcHook);
    private alias Stream = HttpStream!(C.Net, C.Exec);

    Result opCall(C.Net.Stream plain)
    {
        Made!C made;
        made.connected = client.now;
        made.secured = Timings.never;
        if (hasTunnel)
        {
            Unready why;
            if (!openTunnel(plain, why))
                return err!(Made!C, NoGcHook)(why);
        }
        if (!isSecure)
        {
            made.stream = Stream(move(plain));
            return ok!(Unready, NoGcHook)(move(made));
        }
        TlsConnectOptions options = {sessions: (() @trusted => &client.sessions)(), service: link.place.origin.port,
            at: client.config.certificateTime};
        auto secured = connectTls(*client.exec, move(plain), client.tls, *name, options);
        if (secured.hasError)
            return err!(Made!C, NoGcHook)(Unready(secured.error));
        made.stream = Stream(move(secured.value));
        made.secured = client.now;
        return ok!(Unready, NoGcHook)(move(made));
    }

    // HC31.
    private bool openTunnel(ref C.Net.Stream plain, out Unready why)
    {
        bool refused(string rule, ushort status = 0)
        {
            why.http = HttpError(HttpErrorKind.proxy, HttpPhase.connect, Processed.no, status: status, rule: rule);
            return false;
        }

        // HX14: that is not the proxy's fault.
        bool failed(HttpError error, string rule)
        {
            if (error.kind != HttpErrorKind.outOfMemory)
                return refused(rule);
            why.http = HttpError(HttpErrorKind.outOfMemory, HttpPhase.connect, Processed.no,
                rule: "no memory for a tunnel");
            return false;
        }

        bool broke(IoError error)
        {
            why.tls.io = error;
            return false;
        }

        auto engine = Http1Client(client.config.limits, client.memory);
        auto fields = Fields(client.memory);
        const authorization = link.place.proxy.authorization;
        const line = RequestLine("CONNECT", null, TargetForm.tunnel);
        enum string unwritten = "the request for a tunnel could not be written";
        if (authorization.length)
        {
            auto added = fields.add("Proxy-Authorization", authorization);
            if (added.hasError)
                return failed(added.error, unwritten);
        }
        auto asked = engine.request(line, link.place.origin, BodySize.none, fields);
        if (asked.hasError)
            return failed(asked.error, unwritten);
        while (engine.hasPending)
        {
            const(ubyte)[][3] slices;
            size_t count;
            foreach (slice; engine.pending[])
                slices[count++] = (() @trusted => slice[0 .. $])(); // stays until it is sent
            auto sent = plain.sendAll(slices[0 .. count]);
            engine.sent(sent.accepted);
            if (sent.hasError)
                return broke(sent.status.error);
        }

        auto input = SourcedArray!ubyte(client.memory);
        size_t used;
        for (;;)
        {
            const got = (() @trusted => engine.receive(input[][used .. $]))();
            used += got.consumed;
            switch (got.event)
            {
                case Http1Event.head:
                    if (engine.status >= 300)
                        return refused("the proxy refused the tunnel", cast(ushort) engine.status);
                    // Nobody has asked the origin anything yet.
                    return used == input.length || refused("the proxy sent something in front of the tunnel");
                case Http1Event.interim:
                    break;
                case Http1Event.needInput:
                    input.dropFront(used);
                    used = 0;
                    if (!input.reserve(1024))
                        return failed(HttpError(HttpErrorKind.outOfMemory), null);
                    auto more = plain.recvInto(input.spare);
                    if (more.hasError)
                        return broke(more.error);
                    if (more.value == 0)
                        return refused("the proxy ended the connection");
                    input.extend(more.value);
                    break;
                default:
                    return failed(engine.error, "the proxy did not answer in HTTP/1.1");
            }
        }
    }
}
