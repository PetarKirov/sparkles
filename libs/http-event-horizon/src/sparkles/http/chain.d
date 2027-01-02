/**
One call of the client: the requests that it makes until there is a response to return. A
failed one may be repeated, and a redirect may be followed (sections 5 and 6 of
`docs/specs/http/client.md`).
*/
module sparkles.http.chain;

import core.lifetime : move;
import core.time : Duration, MonoTime;

import sparkles.base.memory_source : SourcedArray;

import sparkles.http.config : Request;
import sparkles.http.credentials : Credential;
import sparkles.http.errors : HttpErrorKind, HttpPhase, Processed;
import sparkles.http.exchange : Exchange;
import sparkles.http.failure : ClientError, unsent;
import sparkles.http.fields : Fields;
import sparkles.http.http1 : BodySize, Http1Client, RequestLine, TargetForm;
import sparkles.http.observe : AttemptSeen, NewFields, RequestSeen;
import sparkles.http.pool : Route, Wanted;
import sparkles.http.redirect : becomesGet, describesBody, isRedirect, RedirectStop, redirectTarget;
import sparkles.http.retry : isIdempotent, retryAfter, RetryPolicy;
import sparkles.http.timings : AttemptEnd, Attempts;
import sparkles.http.url : Origin, parseUrl, Scheme, Url;

/// How much of an exchange a call does.
package enum Until : ubyte
{
    response,   /// up to the head of the final response
    connection, /// until the program can write the body
}

/// The place of a source for a request without a body.
package struct NoSource
{
    void rewind() const @safe pure nothrow @nogc
    {
    }
}

/// ditto
package struct Chain(C)
{
    private alias Ex = Exchange!C;

    /// HC23: for each step of a chain of redirects.
    private enum uint attemptsWithoutPolicy = 3;

    private
    {
        C* _client;
        const(Request)* _request;
        const(char)[] _protocol; // to change to, or null
        BodySize _size;

        // What is asked for now.
        Url _url;
        const(char)[] _method;
        bool _hasDroppedBody;
        bool _hasLeft;     // the origin of the first URL, for good
        bool _hasReturned; // to an origin that the chain had left
        Origin _first;

        MonoTime _until;
        Attempts _attempts;
        ulong _number;
        uint _followed;
        SourcedArray!Visited _visited;
    }

    @disable this(this);

    /// A call for `request`, whose body has the given size.
    this(C* client, scope ref const Request request, BodySize size, scope const(char)[] protocol)
    {
        _client = client;
        // Both are borrowed for the time of the call, in which this exists.
        _request = (() @trusted => cast(const(Request)*) cast(size_t) &request)();
        _protocol = (() @trusted => (cast(const(char)*) cast(size_t) protocol.ptr)[0 .. protocol.length])();
        _size = size;
        _method = _request.method;
        _visited = SourcedArray!Visited(client.memory);
    }

    /// Returns the exchange with the final response, or null for the reason `why`.
    Ex* run(Source)(Source* source, Until until, out ClientError why)
    {
        auto url = parseUrl(_request.url, _client.memory);
        if (url.hasError)
        {
            why = ClientError(url.error);
            return null;
        }
        _url = move(url.value);
        _first = _url.origin;
        const now = _client.now, total = _request.times.total;
        _until = total >= MonoTime.max - now ? MonoTime.max : now + total;
        _number = ++_client.requests;
        if (!_client.tidies)
        {
            why = unsent(HttpErrorKind.outOfMemory, "no fiber for the client");
            return null;
        }
        _client.observe!"requestStarted"(seen(1));
        for (;;)
        {
            auto ex = step(source, until, why);
            if (ex is null)
            {
                auto last = AttemptSeen(_number, _attempts.count, 0, why.kind);
                _client.observe!"requestEnded"(last);
                return null;
            }
            if (until == Until.response && follows!Source(ex))
            {
                const isSentAgain = ex.wasAsked && !_hasDroppedBody;
                ex.dispose(); // its fiber may still be at the source
                if (isSentAgain)
                    rewind(source);
                continue;
            }
            ex.isLast = true;
            return ex;
        }
    }

    private RequestSeen seen(uint attempt) return
        => RequestSeen(_number, attempt, _method, (() @trusted => &_url.origin)(),
            (() @trusted => _url.path)());

    // ── repeating ───────────────────────────────────────────────────────────

    // One request of the chain, as often as it may be tried.
    private Ex* step(Source)(Source* source, Until until, ref ClientError why)
    {
        bool isNew;
        for (uint tries = 1;; ++tries)
        {
            auto ex = Ex.make(_client);
            if (ex is null)
            {
                why = unsent(HttpErrorKind.outOfMemory, "no memory for an exchange");
                why.attempts = _attempts;
                return null;
            }
            ++_attempts.count;
            const answered = attempt(ex, source, until, isNew, tries);
            Duration delay;
            if (answered ? until == Until.connection || !repeatsStatus!Source(ex, tries, delay)
                : !repeatsFailure!Source(ex, tries, delay))
            {
                if (answered)
                    return ex;
                why = ex.failure;
                ex.dispose();
                return null;
            }
            isNew = !answered;
            _attempts.note(AttemptEnd(ex.failure.kind, ex.failure.phase, cast(ushort) (answered ? ex.status : 0)));
            _url = move(ex.url);
            const wasAsked = ex.wasAsked;
            ex.dispose();
            if (wasAsked)
                rewind(source);
            if (delay > Duration.zero && _client.env.cap!"clock".sleep(delay).hasError)
            {
                why = unsent(HttpErrorKind.cancelled, "the caller was cancelled between two attempts");
                why.attempts = _attempts;
                return null;
            }
        }
    }

    private static void rewind(Source)(Source* source)
    {
        static if (canRewind!Source)
            source.rewind();
        else
            assert(false, "a body was to be sent again that cannot be");
    }

    private bool canRepeatBody(Source)(Ex* ex) => canRewind!Source || !ex.wasAsked;

    private bool isHarmless() const => _request.repeatable || isIdempotent(_method);

    private uint most() const
        => _client.config.retry.attempts > 1 ? _client.config.retry.attempts : attemptsWithoutPolicy;

    // HC22, HC23, and the failures to connect of HC24.
    private bool repeatsFailure(Source)(Ex* ex, uint tries, ref Duration delay)
    {
        if (tries >= most || !_attempts.canNote || !canRepeatBody!Source(ex) || _client.now >= _until)
            return false;
        const error = ex.failure;
        if (ex.link is null)
        {
            const isConnect = error.phase == HttpPhase.connect && (error.kind == HttpErrorKind.connect
                || error.kind == HttpErrorKind.resolve || error.kind == HttpErrorKind.timeout);
            return isConnect && paysFor(tries, Duration.max, delay);
        }
        switch (error.kind)
        {
            case HttpErrorKind.reset:
            case HttpErrorKind.truncated:
            case HttpErrorKind.protocol:
            case HttpErrorKind.tls:
                break;
            default:
                return false;
        }
        return error.processed == Processed.no || ex.timings.isReused && !ex.wasHeard && isHarmless;
    }

    // HC24.
    private bool repeatsStatus(Source)(Ex* ex, uint tries, ref Duration delay)
    {
        return RetryPolicy.repeats(ex.status) && _attempts.canNote && canRepeatBody!Source(ex)
            && paysFor(tries, retryAfter(ex.engine.fields), delay);
    }

    // Whether the policy lets another attempt follow, and after which pause. `asked` is
    // the one that the server wants.
    private bool paysFor(uint tries, Duration asked, ref Duration delay)
    {
        const policy = (() @trusted => &_client.config.retry)();
        if (tries >= policy.attempts || !isHarmless)
            return false;
        delay = policy.delayAfter(tries, _client.random);
        if (asked != Duration.max)
        {
            if (asked > policy.longestDelay)
                return false;
            if (asked > delay)
                delay = asked;
        }
        if (_until != MonoTime.max && delay >= _until - _client.now)
            return false;
        auto place = _client.pool.placeOf(_lastOrigin, _route);
        return place !is null && place.budget.pay;
    }

    private Route _route;
    private Origin _lastOrigin;

    // ── one attempt ─────────────────────────────────────────────────────────

    private bool attempt(Source)(Ex* ex, Source* source, Until until, bool isNew, uint tries)
    {
        static Duration chosen(Duration own, Duration common) => own == Duration.zero ? common : own;

        const limits = (() @trusted => &_client.config.limits)();
        const times = _request.times;
        ex.number = _number;
        ex.attempts = _attempts;
        ex.timings.queued = _client.now;
        ex.setTimes(chosen(times.head, limits.headTime), chosen(times.bodyIdle, limits.bodyIdleTime), _until);
        auto now = seen(_attempts.count);
        _client.observe!"attemptStarted"(now);

        auto none = Fields.init, more = Fields(_client.memory);
        const(Fields)* own = _request.fields;
        ClientError why;
        _route = routeOf(_url.origin);
        _lastOrigin = _url.origin;
        const isFit = keepFields(own, none, more, why) && addFields(*own, more, now, ex.offersCodings, why);
        ex.url = move(_url);
        if (!isFit)
            return ex.fail(why);

        const size = _hasDroppedBody ? BodySize.none : _size;
        const line = RequestLine(_method, (() @trusted => ex.url.target)(),
            _route.way == Route.Way.proxy ? TargetForm.absolute : TargetForm.path,
            expectsContinue: _request.expectsContinue, upgrade: _protocol);
        auto refused = Http1Client.checkRequest(*limits, line, ex.url.origin, size, *own, (() @trusted => &more)());
        if (refused.hasError)
            return ex.fail(ClientError(refused.error));

        auto place = _client.pool.placeOf(ex.url.origin, _route);
        if (place is null)
            return ex.fail(unsent(HttpErrorKind.outOfMemory, "no memory for an origin"));
        if (tries == 1)
            place.budget.earn;
        auto link = _client.pool.take(place,
            Wanted(isNew, chosen(times.connect, _client.config.connect.race.deadline), _until), why);
        if (link is null)
            return ex.fail(why);
        if (!ex.begin(link, line, size, *own, (() @trusted => &more)()))
            return false;
        if (until == Until.connection)
        {
            ex.letProgramSend();
            return true;
        }
        static if (is(Source == NoSource))
            const isSent = ex.sendHead;
        else
            const isSent = _hasDroppedBody ? ex.sendHead : ex.startUpload(source);
        return isSent && ex.receiveHead;
    }

    // HC27, HC28: if some of the program's fields stay behind, the others go to `more`,
    // and `own` becomes `none`.
    private bool keepFields(ref const(Fields)* own, return ref Fields none, ref Fields more, ref ClientError why)
        @trusted
    {
        if (own is null)
            own = &none;
        if (!_hasLeft && !_hasDroppedBody)
            return true;
        foreach (i; 0 .. own.length)
        {
            const field = (*own)[i];
            if (_hasLeft && field.isSensitive || _hasDroppedBody && describesBody(field.name))
                continue;
            if (more.add(field.name, field.value, field.isSensitive).hasError)
            {
                why = unsent(HttpErrorKind.outOfMemory, "no memory for the fields");
                return false;
            }
        }
        own = &none;
        return true;
    }

    // HC7, HC28, HC31.
    private bool addFields(ref const Fields own, ref Fields more, in RequestSeen now, ref bool offersCodings,
        ref ClientError why)
    {
        bool isMissing(scope const(char)[] name) => own.get(name).isMissing && more.get(name).isMissing;

        bool add(scope const(char)[] name, scope const(char)[] value, bool isSensitive)
        {
            auto added = more.add(name, value, isSensitive);
            if (added.hasError)
                why = ClientError(added.error);
            return !added.hasError;
        }

        const agent = _client.config.userAgent;
        if (agent.length && isMissing("User-Agent") && !add("User-Agent", agent, false))
            return false;
        if (!_hasReturned)
        {
            foreach (ref credential; _request.authorizations)
            {
                auto named = parseUrl(credential.origin, _client.memory);
                if (named.hasError)
                {
                    why = unsent(HttpErrorKind.invalidRequest, "a credential names no origin");
                    return false;
                }
                if (named.value.origin == _url.origin && isMissing(credential.field)
                    && !add(credential.field, credential.value, true))
                    return false;
            }
            foreach (i, ref credential; _client.config.authorizations)
                if (_client.credentialOrigins[][i] == _url.origin && isMissing(credential.field)
                    && !add(credential.field, credential.value, true))
                    return false;
        }
        if (_route.way == Route.Way.proxy && _route.proxy.authorization.length)
        {
            if (!isMissing("Proxy-Authorization"))
            {
                why = unsent(HttpErrorKind.invalidRequest, "the proxy has a credential of its own");
                return false;
            }
            if (!add("Proxy-Authorization", _route.proxy.authorization, true))
                return false;
        }
        const decoding = (() @trusted => &_client.config.decoding)();
        if (decoding.type !is null && _protocol.length == 0 && isMissing("Accept-Encoding") && isMissing("Range"))
        {
            if (!add("Accept-Encoding", decoding.type.accepted, false))
                return false;
            offersCodings = true;
        }
        auto added = NewFields(more);
        _client.observe!"addFields"(now, added);
        return true;
    }

    // HC30, HC39, HC40.
    private Route routeOf(in Origin origin) @trusted
    {
        if (_request.unixSocket.length && origin == _first)
            return Route(Route.Way.unix, _request.unixSocket);
        foreach (i, ref route; _client.config.unixRoutes)
            if (_client.routeOrigins[][i] == origin)
                return Route(Route.Way.unix, route.path);
        if (_client.config.proxies !is null)
            if (auto proxy = _client.config.proxies.choose(origin))
                return Route(origin.scheme == Scheme.https || _protocol.length ? Route.Way.tunnel : Route.Way.proxy,
                    null, proxy);
        return Route.init;
    }

    // ── redirects ───────────────────────────────────────────────────────────

    // Whether there is another request to make instead of returning this response.
    private bool follows(Source)(Ex* ex)
    {
        const most = _client.config.followRedirects;
        if (most == 0 || !isRedirect(ex.status))
            return false;
        Url target;
        ex.redirectStop = _followed >= most ? RedirectStop.tooMany
            : redirectTarget(ex.url, ex.engine.fields, target, _client.memory);
        if (ex.redirectStop != RedirectStop.none)
            return false;
        const gets = becomesGet(ex.status, _method);
        if (!gets && !canRepeatBody!Source(ex))
        {
            ex.redirectStop = RedirectStop.bodyIsGone;
            return false;
        }
        bool hasReturned;
        if (_visited.length == 0 && !visit(ex.url, _method, ex.redirectStop, hasReturned)
            || !visit(target, gets ? "GET" : _method, ex.redirectStop, hasReturned))
            return false;
        if (target.origin != ex.url.origin)
        {
            _hasLeft = true;
            _hasReturned = hasReturned;
        }
        if (gets)
        {
            _method = "GET";
            _hasDroppedBody = true;
        }
        _url = move(target);
        ++_followed;
        return true;
    }

    // Notes a request, unless it was made before.
    private bool visit(ref const Url url, scope const(char)[] method, ref RedirectStop stop, out bool isKnownOrigin)
    {
        Origin.AuthorityText room;
        ulong hash = hashed(url.origin.authority(room, alwaysPort: true), url.origin.scheme);
        Visited now = {origin: hash, request: hashed(url.target, hashed(" ", hashed(method, hash)))};
        foreach (ref before; _visited[])
        {
            if (before.request == now.request)
            {
                stop = RedirectStop.sameAgain;
                return false;
            }
            isKnownOrigin |= before.origin == now.origin;
        }
        if (!_visited.put(now))
        {
            stop = RedirectStop.noMemory;
            return false;
        }
        return true;
    }
}

private enum bool canRewind(Source) = __traits(compiles, (ref Source source) { source.rewind(); });

// A request that was made. Hashes are enough: who finds two that are equal ends a chain
// early, or has credentials withheld.
package struct Visited
{
    ulong origin, request;
}

// FNV-1a.
private ulong hashed(scope const(char)[] text, ulong from) @safe pure nothrow @nogc
{
    ulong hash = from ^ 0xcbf2_9ce4_8422_2325;
    foreach (c; text)
        hash = (hash ^ c) * 0x0000_0100_0000_01b3;
    return hash;
}
