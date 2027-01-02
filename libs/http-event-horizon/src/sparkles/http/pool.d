/**
The connections of one client: who may use which, who waits for one, and what becomes of
them between two requests (section 3 of `docs/specs/http/client.md`).

One fiber looks after each connection for as long as it exists. It makes the connection,
watches it while nobody uses it, reads the rest of a response that was dropped, and closes
it. A fiber that sends a request borrows the connection meanwhile. All of them run on one
loop, so nothing here is locked, and whatever is decided without waiting is decided at once.
*/
module sparkles.http.pool;

import core.lifetime : emplace, move;
import core.memory : GC;
import core.time : Duration, MonoTime;

import sparkles.base.memory_source : MemorySource, SourcedArray;

import sparkles.event_horizon.clock : timeUntil;
import sparkles.event_horizon.errors : ErrorKind;
import sparkles.event_horizon.scope_ : checkCancellation, protect, Scope, withDeadline, withScope;

import sparkles.http.dial : dial;
import sparkles.http.errors : HttpErrorKind, HttpLimit, HttpPhase;
import sparkles.http.failure : ClientError, unsent;
import sparkles.http.http1 : Http1Client, Http1Event;
import sparkles.http.proxy : Proxy;
import sparkles.http.retry : RetryBudget;
import sparkles.http.signal : Signal;
import sparkles.http.states : SideState;
import sparkles.http.stream : Account, HttpStream;
import sparkles.http.timings : Timings;
import sparkles.http.url : Origin;

/// How a connection reaches its origin (HC12). The proxies of a client never change, so
/// that the way and the origin name one.
package struct Route
{
    enum Way : ubyte
    {
        direct,
        proxy,  /// the proxy reads the requests
        tunnel, /// it passes the bytes on
        unix,   /// over the socket `path`
    }

    Way way;
    const(char)[] path;
    const(Proxy)* proxy;
}

/// A connection, with what belongs to it between two requests. It stays where it is.
package struct Link(C)
{
    private alias X = C.Exec;

    enum State : ubyte
    {
        busy,       /// it is being made, or an exchange uses it
        idle,       /// anybody may take it
        draining,   /// the rest of a response is read
        dead,       /// it will be closed
        handedOver, /// its stream belongs to somebody else
    }

    @disable this(this);

    C* client;
    Place!C* place;
    Http1Client engine;
    HttpStream!(C.Net, X) stream;
    SourcedArray!ubyte input; /// received; the first `used` bytes are done with
    size_t used;
    State state;
    Timings timings;     /// of its making
    bool hasServed;      /// a request before this one
    bool isRude;         /// it is closed without a goodbye
    ulong drainLeft;     /// with `draining`: how much of the body may still be thrown away
    ClientError failure; /// why it could not be made
    Duration dialTime;   /// how long that may take

    package // of this module
    {
        Link* nextIdle, previousIdle; // in the list of the idle ones
        Link* nextMaking;             // in the list of those that are being made
        Waiter!C* wantedBy;           // who waits for this one, which is being made
        MonoTime begunAt;
        MonoTime idleSince;
        bool isUnwanted; // it is being made, and was given up
        bool isRetired;  // it makes room for another one
        bool wasOpened;
        bool isHeadless; // it was handed over, and the exchange is over
        bool hasKeeper = true;

        Scope!X* making, watching; // while the keeper does that
        bool isHeard;              // the watch ended because the peer did something
        Signal turn, watched;
    }

    static Link* make()(C* client, Place!C* place) @trusted
    {
        auto memory = client.memory;
        auto block = memory(null, Link.sizeof);
        if (block is null)
            return null;
        auto made = emplace(cast(Link*) block);
        // A stream of a test's network refers to memory of the collector.
        GC.addRange(block, Link.sizeof);
        made.client = client;
        made.place = place;
        emplace(&made.engine, client.config.limits, memory);
        emplace(&made.input, memory);
        return made;
    }

    void free()()
    {
        auto memory = client.memory;
        destroy!false(this);
        (() @trusted {
            GC.removeRange(&this);
            memory(&this, 0);
        })();
    }

    private Link* me() @trusted pure nothrow @nogc => &this; // it does not move

    // ── its fiber ───────────────────────────────────────────────────────────

    private void keep()()
    {
        bool made;
        cast(void) withScope!((ref sc) {
            making = (() @trusted => &sc)();
            scope (exit)
                making = null;
            if (!isUnwanted)
                made = dial(this);
        })(*client.exec);
        client.pool.dialled(me, made);
        for (;;)
            final switch (state)
            {
                case State.busy:
                    if (turn.wait(*client.exec).hasError && state == State.busy)
                    {
                        // The client ends, and an exchange still has the connection.
                        hasKeeper = false;
                        return;
                    }
                    break;
                case State.idle:
                    watch();
                    break;
                case State.draining:
                    drain();
                    break;
                case State.dead:
                    client.pool.end(me);
                    return;
                case State.handedOver:
                    hasKeeper = false;
                    if (isHeadless)
                        free();
                    return;
            }
    }

    // HC14.
    private void watch()()
    {
        const left = idleSince + client.config.limits.idleTime - client.now;
        isHeard = true;
        if (left > Duration.zero)
            cast(void) withDeadline!((ref sc) {
                watching = (() @trusted => &sc)();
                scope (exit)
                    watching = null;
                ubyte[1] one;
                auto got = stream.recvInto(one[]);
                isHeard = !(got.hasError && got.error.kind == ErrorKind.cancelled);
            })(*client.exec, left);
        if (state == State.busy) // somebody took it, and waits to hear how it is
        {
            watched.tell();
            return;
        }
        if (state == State.idle)
            client.pool.forget(me);
        state = State.dead;
    }

    /// Whether the peer was still there. For who has just taken an idle connection.
    private bool answers()()
    {
        if (watching is null) // it was idle for no time
            return true;
        watching.cancel();
        cast(void) protect!(() => watched.wait(*client.exec))(*client.exec);
        return !isHeard;
    }

    // HC5, HL22.
    private void drain()()
    {
        bool isOver;
        cast(void) withDeadline!((ref sc) {
            for (;;)
            {
                if (skim(drainLeft, isOver))
                    return;
                auto got = stream.recvInto(input.spare);
                if (got.hasError || got.value == 0)
                    return;
                input.extend(got.value);
            }
        })(*client.exec, client.config.limits.drainTime);
        if (isOver && checkCancellation(*client.exec).hasError)
            isOver = false;
        if (isOver)
            client.pool.give(me);
        else
        {
            isRude = true;
            state = State.dead;
        }
    }

    /**
    Takes what has been received of a response that nobody reads, without waiting. True if
    nothing more can come of it; `isOver` says whether the connection can be used again.
    `left` is how much of the body may still be thrown away.
    */
    bool skim()(ref ulong left, out bool isOver)
    {
        for (;;)
        {
            if (engine.isIdle)
            {
                isOver = input.length == used; // H1C2
                return true;
            }
            const rest = engine.bodyLeft;
            if (rest != ulong.max && rest > left)
                return true;
            const got = (() @trusted => engine.receive(input[][used .. $]))();
            used += got.consumed;
            switch (got.event)
            {
                case Http1Event.data:
                    if (got.data.length > left)
                        return true;
                    left -= got.data.length;
                    break;
                case Http1Event.trailers:
                case Http1Event.end:
                    break;
                case Http1Event.needInput:
                    input.dropFront(used);
                    used = 0;
                    return input.length == client.config.limits.receiveBuffer
                        || !input.reserve(client.config.limits.receiveBuffer - input.length);
                default:
                    return true;
            }
            if (!engine.isIdle && engine.theirs == SideState.mustClose)
                return true;
        }
    }
}

/// A fiber that waits for a connection. It is on the stack of that fiber.
private struct Waiter(C)
{
    Waiter* next;
    Link!C* got;
    ClientError why;
    ulong number;       // the smallest has waited longest
    bool isOver;        // it has a connection, or `why`
    bool wantsNew;      // it takes no connection that served before
    Link!C* dial;       // the connection that is being made for it, or null
    MonoTime dialledAt; // since when one is
    Duration ownLimit;
    Signal news;

    // The end of its own time, unless the connection ends its own earlier and says why.
    MonoTime until() const
    {
        if (dial is null || dial.begunAt - dialledAt + dial.dialTime <= ownLimit)
            return MonoTime.max;
        return dialledAt + ownLimit;
    }
}

/// What a client knows about an origin and a way to it, and who waits there.
package struct Place(C)
{
    @disable this(this);

    Origin origin;
    Route.Way way;
    RetryBudget budget;
    const(Proxy)* proxy;
    SourcedArray!char path;

    package // of this module
    {
        Place* next;
        ulong usedAt;
        uint open;     // connections, with those being made and those handed over
        uint dialling; // those being made and not given up
        uint waiting;
        Waiter!C* firstWaiter;
        Link!C* firstIdle, lastIdle; // the one that was used last is the first
        Link!C* firstMaking;
        Account account;
    }

    // Who has waited longest of those for whom no connection is being made, or null.
    private Waiter!C* undialled()
    {
        for (auto w = firstWaiter; w !is null; w = w.next)
            if (w.dial is null)
                return w;
        return null;
    }

    // A connection that is being made for nobody, or null.
    private Link!C* spare()
    {
        for (auto link = firstMaking; link !is null; link = link.nextMaking)
            if (link.wantedBy is null && !link.isUnwanted)
                return link;
        return null;
    }
}

/*
A connection is made and closed by a fiber that needs the pool, and the pool needs the
fiber. The compiler cannot infer attributes around such a circle, wherever a program enters
it. So the pool begins a connection through a pointer, whose type says what the parts have
that the program chose.
*/
private template attributesOf(C)
{
    private static void parts()(ref Scope!(C.Exec) scope_, ref HttpStream!(C.Net, C.Exec) stream, ref C.Env env,
        ref C.Observer observer, in Origin origin)
    {
        cast(void) scope_.trySpawnDaemon(null);
        stream.drop();
        stream.close();
        destroy!false(stream);
        cast(void) env.cap!"clock".now;
        static if (__traits(hasMember, C.Observer, "connectionClosed"))
            observer.connectionClosed(origin);
    }

    enum string attributesOf = () {
        string all;
        foreach (attribute; __traits(getFunctionAttributes, parts!()))
            if (attribute == "@safe" || attribute == "nothrow" || attribute == "@nogc")
                all ~= attribute ~ " ";
        return all;
    }();
}

/// What a request asks the pool for.
package struct Wanted
{
    bool isNew;            /// no connection that served before (HC23)
    Duration connectLimit; /// of this request
    MonoTime until;        /// the end of the whole exchange
}

/// ditto
package struct Pool(C)
{
    private alias L = Link!C;
    private alias P = Place!C;

    /// HC16: of more origins than this, those used last are remembered.
    private enum uint remembered = 256;

    private C* _client;
    private P* _places;
    private uint _count, _open, _waiting, _closing;
    private ulong _clock;
    mixin("private void function(ref Pool, P*) " ~ attributesOf!C ~ "_begin;");

    @disable this(this);

    package void start()(C* client)
    {
        _client = client;
        _begin = &beginAt!();
    }

    private static void beginAt()(ref Pool pool, P* place)
    {
        pool.dialFor(place);
    }

    /// Frees what is remembered. No connection is left.
    package void stop()()
    {
        settle();
        assert(_open == 0, "a connection that was handed over outlived its client");
        while (_places !is null)
        {
            auto place = _places;
            _places = place.next;
            dispose(place);
        }
        _count = 0;
    }

    /// Whether nobody has a connection any more.
    package bool isOver()()
    {
        settle();
        return _open == 0;
    }

    /// The connections that exist.
    uint open() const => _open;

    /// The place of a route, or null without memory. It stays as long as somebody holds
    /// a connection of it, or waits.
    P* placeOf()(in Origin origin, in Route route)
    {
        ++_clock;
        P* oldest;
        for (auto p = _places; p !is null; p = p.next)
        {
            if (p.way == route.way && p.origin == origin && p.path[] == route.path)
            {
                p.usedAt = _clock;
                return p;
            }
            if (p.open == 0 && p.waiting == 0 && (oldest is null || p.usedAt < oldest.usedAt))
                oldest = p;
        }
        if (_count >= remembered && oldest !is null)
            drop(oldest);
        auto made = (() @trusted {
            auto block = _client.memory()(null, P.sizeof);
            return block is null ? null : emplace(cast(P*) block);
        })();
        if (made is null)
            return null;
        made.origin = origin;
        made.way = route.way;
        // It belongs to the client's configuration.
        made.proxy = (() @trusted => cast(const(Proxy)*) cast(size_t) route.proxy)();
        (() @trusted { emplace(&made.path, _client.memory); })();
        if (!made.path.put(route.path))
        {
            dispose(made);
            return null;
        }
        made.usedAt = _clock;
        made.account.news = (() @trusted => &_client.tidying)();
        made.next = _places;
        _places = made;
        ++_count;
        return made;
    }

    private void drop()(P* place)
    {
        for (auto at = (() @trusted => &_places)(); *at !is null; at = (() @trusted => &(*at).next)())
            if (*at is place)
            {
                *at = place.next;
                break;
            }
        --_count;
        dispose(place);
    }

    private void dispose()(P* place)
    {
        auto memory = _client.memory;
        destroy!false(*place);
        (() @trusted => memory(place, 0))();
    }

    // ── taking and giving ───────────────────────────────────────────────────

    /// HC14, HC15: a connection of `place`, which may have to be made first. Null for the
    /// reason `why`.
    L* take()(P* place, in Wanted wanted, out ClientError why)
    {
        if (!wanted.isNew)
            while (place.firstIdle !is null)
            {
                auto link = place.firstIdle;
                forget(link);
                link.state = L.State.busy;
                if (link.answers)
                    return link;
                link.state = L.State.dead;
                link.turn.tell();
            }

        if (_waiting >= _client.config.limits.waiting)
        {
            why = unsent(HttpErrorKind.busy, "too many requests wait for a connection", HttpPhase.connect);
            why.http.limit = HttpLimit.waiting;
            return null;
        }
        Waiter!C waiter;
        waiter.number = ++_clock;
        waiter.wantsNew = wanted.isNew;
        waiter.ownLimit = wanted.connectLimit;
        auto me = (() @trusted => &waiter)(); // it leaves the list before this returns
        auto last = (() @trusted => &place.firstWaiter)();
        while (*last !is null)
            last = (() @trusted => &(*last).next)();
        *last = me;
        ++place.waiting;
        ++_waiting;
        serve(place);

        while (!waiter.isOver)
        {
            MonoTime until = waiter.until;
            if (wanted.until < until)
                until = wanted.until;
            const left = timeUntil(until, _client.now);
            if (left == Duration.zero)
            {
                why = unsent(HttpErrorKind.timeout, "no connection in time", HttpPhase.connect);
                leave(place, me);
                return null;
            }
            cast(void) withDeadline!((ref sc) => waiter.news.wait(*_client.exec).hasError)(*_client.exec, left);
            if (!waiter.isOver && checkCancellation(*_client.exec).hasError)
            {
                why = unsent(HttpErrorKind.cancelled, "the caller was cancelled", HttpPhase.connect);
                leave(place, me);
                return null;
            }
        }
        why = waiter.why;
        return waiter.got;
    }

    /// Takes a connection back from an exchange. `isOver` says that both messages are
    /// complete and nothing is left over (H1C2); `isDrainable`, that only the rest of the
    /// response is missing.
    void giveBack()(L* link, bool isOver, bool isDrainable)
    {
        link.hasServed = true;
        if (!link.hasKeeper)
        {
            link.isRude |= !isOver;
            end(link);
            return;
        }
        if (isOver)
            give(link);
        else
        {
            link.state = isDrainable ? L.State.draining : L.State.dead;
            link.turn.tell();
        }
    }

    // A connection that can be used: for who waits, or to keep.
    private void give()(L* link)
    {
        auto place = link.place;
        auto beganFor = link.wantedBy;
        link.wantedBy = null;
        for (auto w = place.firstWaiter; w !is null; w = w.next)
        {
            if (w.wantsNew && link.hasServed)
                continue;
            remove(place, w);
            auto other = w.dial;
            if (beganFor !is null && beganFor !is w)
                wants(beganFor, other); // in exchange
            else if (other !is null)
                other.wantedBy = null;
            w.dial = null;
            link.state = L.State.busy;
            w.got = link;
            w.isOver = true;
            w.news.tell();
            serve(place);
            return;
        }
        // One at a time: when it has gone, `serveAll` looks whether more have to.
        if (_closing == 0 && _open >= _client.config.limits.connections && longestWaiting !is null)
        {
            link.state = L.State.dead; // HC15: for another origin
            link.isRetired = true;
            ++_closing;
        }
        else
        {
            link.state = L.State.idle;
            link.idleSince = _client.now;
            destroy!false(link.input); // all of it is used; what it frees is there for others
            link.used = 0;
            link.nextIdle = place.firstIdle;
            link.previousIdle = null;
            if (place.firstIdle !is null)
                place.firstIdle.previousIdle = link;
            else
                place.lastIdle = link;
            place.firstIdle = link;
        }
        link.turn.tell();
        if (place.waiting != 0)
            serve(place);
    }

    /// Takes a connection from the idle ones of its place.
    private void forget()(L* link)
    {
        auto place = link.place;
        (link.previousIdle is null ? place.firstIdle : link.previousIdle.nextIdle) = link.nextIdle;
        (link.nextIdle is null ? place.lastIdle : link.nextIdle.previousIdle) = link.previousIdle;
        link.nextIdle = link.previousIdle = null;
    }

    // ── making and closing ──────────────────────────────────────────────────

    // Begins to make connections while more requests wait at `place` than are being made.
    private void serve()(P* place)
    {
        const limits = &_client.config.limits;
        handOn(place);
        while (place.dialling < place.waiting)
        {
            if (place.open >= limits.connectionsPerOrigin)
            {
                // Only who wants a new one waits while others are idle.
                if (_closing == 0 && place.lastIdle !is null)
                    retire(place.lastIdle);
                return;
            }
            if (_open >= limits.connections)
            {
                if (_closing == 0)
                    if (auto link = longestIdle)
                        retire(link);
                return;
            }
            _begin(this, place);
        }
    }

    // For whoever has waited longest, after a connection has gone.
    private void serveAll()()
    {
        while (_open < _client.config.limits.connections)
        {
            auto place = longestWaiting;
            if (place is null)
                break;
            _begin(this, place);
        }
        if (_waiting != 0)
            for (auto p = _places; p !is null; p = p.next)
                if (p.dialling < p.waiting)
                    serve(p);
    }

    private P* longestWaiting()()
    {
        P* best;
        ulong number = ulong.max;
        if (_waiting != 0)
            for (auto p = _places; p !is null; p = p.next)
                if (p.dialling < p.waiting && p.open < _client.config.limits.connectionsPerOrigin
                    && p.undialled.number < number)
                {
                    best = p;
                    number = p.undialled.number;
                }
        return best;
    }

    private L* longestIdle()()
    {
        L* best;
        for (auto p = _places; p !is null; p = p.next)
            if (p.lastIdle !is null && (best is null || p.lastIdle.idleSince < best.idleSince))
                best = p.lastIdle;
        return best;
    }

    private void retire()(L* link)
    {
        ++_closing;
        link.isRetired = true;
        forget(link);
        link.state = L.State.dead;
        if (link.watching !is null)
            link.watching.cancel();
        link.turn.tell();
    }

    private void dialFor()(P* place)
    {
        auto waiter = place.undialled;
        auto link = L.make(_client, place);
        string missing = "no memory for a connection";
        if (link !is null)
        {
            const common = _client.config.connect.race.deadline;
            link.dialTime = waiter.ownLimit > common ? waiter.ownLimit : common;
            link.begunAt = _client.now;
            if (_client.scope_.trySpawnDaemon(keeper(link)))
            {
                ++_open;
                ++place.open;
                ++place.dialling;
                link.nextMaking = place.firstMaking;
                place.firstMaking = link;
                wants(waiter, link);
                return;
            }
            link.free();
            missing = "no fiber for a connection";
        }
        refuse(place, waiter, unsent(HttpErrorKind.outOfMemory, missing, HttpPhase.connect));
    }

    // The connection that is being made for a waiter is now `link`, which may be null. Its
    // own time begins with the first one.
    private void wants()(Waiter!C* waiter, L* link)
    {
        if (waiter.dial is null)
            waiter.dialledAt = _client.now;
        waiter.dial = link;
        if (link !is null)
            link.wantedBy = waiter;
        waiter.news.tell();
    }

    // HC16: a connection that was begun for somebody who has gone is for the next one.
    private void handOn()(P* place)
    {
        for (;;)
        {
            auto link = place.spare;
            auto waiter = link is null ? null : place.undialled;
            if (waiter is null)
                return;
            wants(waiter, link);
        }
    }

    private static void delegate() keeper(L* link) @trusted nothrow @nogc => &link.keep!();

    private void refuse()(P* place, Waiter!C* waiter, ClientError why)
    {
        remove(place, waiter);
        waiter.why = why;
        waiter.isOver = true;
        waiter.news.tell();
    }

    private void remove()(P* place, Waiter!C* waiter)
    {
        for (auto at = (() @trusted => &place.firstWaiter)(); *at !is null; at = (() @trusted => &(*at).next)())
            if (*at is waiter)
            {
                *at = waiter.next;
                --place.waiting;
                --_waiting;
                return;
            }
    }

    // HC16: nobody needs what was being made for a request that gave up, unless others wait.
    private void leave()(P* place, Waiter!C* waiter)
    {
        remove(place, waiter);
        auto link = waiter.dial;
        if (link is null)
            return;
        link.wantedBy = null;
        handOn(place);
        if (link.wantedBy !is null)
            return;
        link.isUnwanted = true;
        --place.dialling;
        if (link.making !is null)
            link.making.cancel();
    }

    // A connection was made, or not.
    private void dialled()(L* link, bool isMade)
    {
        auto place = link.place;
        for (auto at = (() @trusted => &place.firstMaking)(); *at !is null; at = (() @trusted => &(*at).nextMaking)())
            if (*at is link)
            {
                *at = link.nextMaking;
                break;
            }
        link.nextMaking = null;
        if (!link.isUnwanted)
            --place.dialling;
        if (isMade)
        {
            link.wasOpened = true;
            _client.observe!"connectionOpened"(place.origin, link.timings);
            give(link);
            return;
        }
        link.state = L.State.dead;
        link.isRude = true;
        if (link.isUnwanted)
            return;
        if (auto waiter = link.wantedBy)
        {
            link.wantedBy = null;
            if (auto other = place.spare)
                wants(waiter, other);
            else
                refuse(place, waiter, link.failure);
        }
        // HC16: the last one fails for all who wait, also while there are connections that
        // could serve them later.
        while (place.dialling == 0 && place.firstWaiter !is null)
            refuse(place, place.firstWaiter, link.failure);
    }

    // Closes, which may take a moment, and frees.
    private void end()(L* link)
    {
        if (link.isRude)
            link.stream.drop();
        else
            link.stream.close();
        auto place = link.place;
        if (link.wasOpened)
            _client.observe!"connectionClosed"(place.origin);
        _closing -= link.isRetired;
        _client.touch();
        link.free();
        --place.open;
        --_open;
        serveAll();
    }

    /// An exchange keeps the head of an upgraded connection, whose stream is gone.
    void handOver()(L* link)
    {
        link.state = L.State.handedOver;
        link.turn.tell();
    }

    /// Frees what `handOver` left. The connection still counts.
    void freeHead()(L* link)
    {
        if (link.hasKeeper)
        {
            // Its fiber has not run since; it must not find the memory gone.
            link.isHeadless = true;
            return;
        }
        link.free();
    }

    /// Counts the connections that their owners have closed.
    package void settle()()
    {
        bool any;
        for (auto p = _places; p !is null; p = p.next)
        {
            const n = p.account.takeReturned;
            p.open -= n;
            _open -= n;
            any |= n != 0;
            foreach (_; 0 .. n)
                _client.observe!"connectionClosed"(p.origin);
        }
        if (any)
            serveAll();
    }
}
