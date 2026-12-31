/**
Name resolution (networking.md §5): the `resolver` capability, the names that
need no resolver, a cache in front of one, and a scripted one for tests. The
resolver of the operating system is in `system_resolver`.

$(B Effects-side module): imports no ring, loop or scheduler.
*/
module sparkles.event_horizon.resolver;

import core.lifetime : emplace, move;
import core.memory : pureFree, pureMalloc;
import core.stdc.errno : ECANCELED, EPIPE;
import core.time : Duration, MonoTime, seconds;

import sparkles.base.buffer : InlineBuffer;
import sparkles.event_horizon.address;
import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.capability : isCapability, isTimedWaker, ParkResult;
import sparkles.event_horizon.cause : FiberContext, Interrupt, InterruptKind, interruptFiber,
    interruptRequested;
import sparkles.event_horizon.clock : isClock;
import sparkles.event_horizon.errors : ErrorKind, IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.event_horizon.scope_ : isScope;

/// The answer to one question (EHN19).
struct LookupResult
{
    /// The most addresses an answer holds.
    enum uint maxAddresses = 16;

    InlineBuffer!(SockAddr, maxAddresses) addresses; /// port 0, in the source's order
    Duration ttl;                                    /// how long it is valid; zero: unknown
    uint dropped;                                    /// answers that did not fit

    /// Adds an address, or counts it as dropped.
    void add(SockAddr address) @safe pure nothrow @nogc
    {
        if (!addresses.tryWrite((scope ref w) { w.put(address); }))
            ++dropped;
    }

    /// Forgets the answer.
    void clear() @safe pure nothrow @nogc
    {
        addresses.clear();
        ttl = Duration.zero;
        dropped = 0;
    }
}

/**
A source of addresses. `lookup` answers for one family: a name that exists
without an address of that family succeeds with none, one that does not exist
fails with `notFound`, and one that could not be asked about with `unavailable`.
*/
enum bool isResolver(R) = isCapability!R && R.capName == "resolver"
    && __traits(compiles, (ref R r, scope const(char)[] host, ref LookupResult result) {
        IoResult!void answered = r.lookup(host, AddressFamily.ipv6, result);
    });

/// The longest name that is asked about, without its trailing dot.
enum size_t maxHostName = 253;

/**
Answers literal addresses and `localhost` itself and asks `resolver` for every
other name (EHN20). What only looks like an address is refused with
`invalidArgument`, because the resolver of the system would read it as one.
*/
IoResult!void resolveHost(R)(ref R resolver, in char[] host, AddressFamily family,
    ref LookupResult result)
if (isResolver!R)
in (family == AddressFamily.ipv4 || family == AddressFamily.ipv6)
{
    result.clear();
    SockAddr literal;
    final switch (classifyHost(host, literal))
    {
        case HostKind.invalid:
            return ioErr!void(ErrorKind.invalidArgument, OpKind.none, 0, IoErrorStage.submit,
                "not a host name");
        case HostKind.literal:
            if (literal.family == family)
                result.add(literal);
            return ioOk();
        case HostKind.localhost:
            result.add(family == AddressFamily.ipv6 ? ipv6("::1", 0) : ipv4("127.0.0.1", 0));
            return ioOk();
        case HostKind.name:
            return resolver.lookup(host, family, result);
    }
}

/// `host` without one trailing dot, as names are compared and as TLS wants it.
inout(char)[] withoutTrailingDot(return scope inout(char)[] host) @safe pure nothrow @nogc
    => host.length > 0 && host[$ - 1] == '.' ? host[0 .. $ - 1] : host;

/// What a host is, before anybody is asked.
enum HostKind : ubyte
{
    name,      /// to be looked up
    literal,   /// an address
    localhost, /// `localhost`, or a name under it
    invalid,   /// neither a name nor an address
}

/// Tells what `host` is, and the address of a literal, with port 0.
HostKind classifyHost(in char[] host, out SockAddr literal) @safe pure nothrow @nogc
{
    const name = withoutTrailingDot(host);
    bool special;
    foreach (c; name)
    {
        // A control character or a space; a NUL would end the name for C.
        if (c <= ' ' || c == 0x7f)
            return HostKind.invalid;
        special |= c == ':' || c == '%';
    }
    if (name.length == 0 || name.length > maxHostName)
        return HostKind.invalid;

    auto address = parseIpAddress(special ? host : name, 0);
    if (address.hasValue)
    {
        literal = address.value;
        return HostKind.literal;
    }
    size_t start = name.length;
    while (start > 0 && name[start - 1] != '.')
        --start;
    const label = name[start .. $];
    if (special || looksNumeric(label))
        return HostKind.invalid;
    enum local = "localhost";
    if (label.length == local.length)
    {
        bool same = true;
        foreach (i, c; label)
            same &= lower(c) == local[i];
        if (same)
            return HostKind.localhost;
    }
    return HostKind.name;
}

/// Whether the last label makes the system read the name as an IPv4 address.
private bool looksNumeric(in char[] label) @safe pure nothrow @nogc
{
    if (label.length >= 2 && label[0] == '0' && lower(label[1]) == 'x')
        return true;
    foreach (c; label)
        if (c < '0' || c > '9')
            return false;
    return true; // digits only, or an empty label, which no name ends with
}

private char lower(char c) @safe pure nothrow @nogc
    => c >= 'A' && c <= 'Z' ? cast(char)(c | 0x20) : c;

// ── the cache ───────────────────────────────────────────────────────────────

/**
Remembers what `R` answered and asks it once for concurrent questions about one
name (EHN23). A successful answer is kept for its `ttl`, or for `unknownTtl`
when that is unknown; a failure is never kept.

The questions run as children of the scope given at creation, which must outlive
the cache. One is cancelled when nobody waits for it any more. The cache belongs
to one loop.
*/
struct CachingResolver(R, Sc, Clk)
if (isResolver!R && isScope!Sc && isClock!Clk)
{
    /// The name of the capability.
    enum string capName = "resolver";

    /// How long an answer without a `ttl` is kept.
    enum Duration unknownTtl = 10.seconds;

    /// The most names and families remembered; the oldest gives way.
    enum uint maxEntries = 256;

    @disable this(this);

    /// Asks `resolver`, a copy of which goes with each question.
    this(R resolver, Sc* questions, Clk clock)
    {
        _resolver = resolver;
        _scope = questions;
        _clock = clock;
    }

    /// Called by `core.lifetime.move` on the new value.
    void opPostMove(ref const CachingResolver) const @safe pure nothrow @nogc
    {
        assert(_flights is null, "a cache was moved while it asks");
    }

    ~this()
    {
        while (_flights !is null)
        {
            auto flight = _flights;
            land(flight);
            flight.abandon();
        }
        while (_newest !is null)
            remove(_newest);
    }

    /// The operation of the capability.
    IoResult!void lookup(in char[] host, AddressFamily family, ref LookupResult result)
    {
        result.clear();
        auto exec = _scope._exec;
        if (interruptRequested(*exec.currentContext()))
            return ioErr!void(ECANCELED, OpKind.none, IoErrorStage.submit, "lookup interrupted");
        if (host.length > maxHostName + 1)
            return ioErr!void(ErrorKind.invalidArgument, OpKind.none, 0, IoErrorStage.submit,
                "the name is too long");
        char[maxHostName + 1] folded = void;
        foreach (i, c; host)
            folded[i] = lower(c);
        const name = folded[0 .. host.length];

        if (auto entry = find(name, family))
        {
            if (_clock.now < entry.until)
            {
                foreach (ref a; entry.addresses)
                    result.add(a);
                result.ttl = entry.ttl;
                result.dropped = entry.dropped;
                return ioOk();
            }
            remove(entry);
        }

        auto flight = _flights;
        while (flight !is null && !(flight.family == family && flight.name == name))
            flight = flight.next;
        const joined = flight !is null;
        if (!joined)
            flight = Flight.make((() @trusted => &this)(), name, family);
        if (flight is null)
            return exhausted("no memory for the lookup");
        ++flight.owners;
        scope (exit)
            flight.release();
        if (!joined)
        {
            ++flight.owners;
            if (!_scope.trySpawnWith(Ticket(flight), &Flight.run))
            {
                land(flight);
                return exhausted("no fiber for the lookup");
            }
        }

        ++flight.waiters;
        const waited = flight.landed.acquire(*exec);
        --flight.waiters;
        if (flight.finished)
        {
            result = flight.result;
            return flight.status;
        }
        assert(waited.hasError && waited.error.kind == ErrorKind.cancelled);
        if (flight.waiters == 0)
        {
            land(flight);
            flight.abandon();
        }
        return ioErr!void(ECANCELED, OpKind.none, IoErrorStage.completion, "lookup interrupted");
    }

    /// Answers that are kept now, whether still valid or not.
    uint length() const => _count;

    /// Forgets every answer. Questions that are under way go on.
    void clear()
    {
        while (_newest !is null)
            remove(_newest);
    }

private:
    static IoResult!void exhausted(string context) @safe pure nothrow @nogc
        => ioErr!void(ErrorKind.resourceExhausted, OpKind.none, 0, IoErrorStage.submit, context);

    // ── what is kept ────────────────────────────────────────────────────────

    /// One answer, in one block of memory with its addresses and its name.
    static struct Entry
    {
        Entry* newer, older;
        MonoTime until;
        Duration ttl;
        AddressFamily family;
        ushort nameLength;
        uint count, dropped;

        inout(SockAddr)[] addresses() inout @trusted return
            => (cast(inout(SockAddr)*) (&this + 1))[0 .. count];

        inout(char)[] name() inout @trusted return
            => (cast(inout(char)*) ((cast(inout(SockAddr)*) (&this + 1)) + count))[0 .. nameLength];
    }

    static assert(SockAddr.alignof <= Entry.alignof);

    Entry* find(in char[] name, AddressFamily family)
    {
        for (auto e = _newest; e !is null; e = e.older)
            if (e.family == family && e.name == name)
                return e;
        return null;
    }

    void store(in char[] name, AddressFamily family, ref const LookupResult answer)
    {
        if (auto old = find(name, family))
            remove(old);
        if (_count == maxEntries)
            remove(_oldest);
        const count = answer.addresses.length;
        auto memory = (() @trusted => pureMalloc(Entry.sizeof + count * SockAddr.sizeof
            + name.length))();
        if (memory is null)
            return; // it is only a cache
        auto e = (() @trusted => emplace(cast(Entry*) memory))();
        e.family = family;
        e.count = cast(uint) count;
        e.nameLength = cast(ushort) name.length;
        e.ttl = answer.ttl;
        e.dropped = answer.dropped;
        e.until = _clock.now + (answer.ttl > Duration.zero ? answer.ttl : unknownTtl);
        e.addresses[] = answer.addresses[];
        e.name[] = name[];
        e.older = _newest;
        (_newest is null ? _oldest : _newest.newer) = e;
        _newest = e;
        ++_count;
    }

    void remove(Entry* e)
    {
        (e.newer is null ? _newest : e.newer.older) = e.older;
        (e.older is null ? _oldest : e.older.newer) = e.newer;
        --_count;
        (() @trusted => pureFree(e))();
    }

    // ── what is asked ───────────────────────────────────────────────────────

    /**
    One question that is being asked. It owns all that the asking fiber touches,
    so that the cache may end before it. Its owners are that fiber and everybody
    who waits; the cache's list is none.
    */
    static struct Flight
    {
        @disable this(this);

        Flight* next;
        CachingResolver* cache; // null once it has left the cache's list
        R resolver;
        AddressFamily family;
        LookupResult result;
        IoResult!void status;
        Admission landed; // closed when the answer is there
        FiberContext* fiber;
        uint owners, waiters;
        bool finished, abandoned;
        ushort nameLength;
        char[maxHostName + 1] text;

        const(char)[] name() const return => text[0 .. nameLength];

        static Flight* make(CachingResolver* cache, in char[] name, AddressFamily family) @trusted
        {
            auto f = cast(Flight*) pureMalloc(Flight.sizeof);
            if (f is null)
                return null;
            emplace(f);
            emplace(&f.landed, 1, 1);
            f.cache = cache;
            f.resolver = cache._resolver;
            f.family = family;
            f.nameLength = cast(ushort) name.length;
            f.text[0 .. name.length] = name[];
            f.next = cache._flights;
            cache._flights = f;
            return f;
        }

        void release() @trusted
        {
            if (--owners > 0)
                return;
            destroy!false(this);
            pureFree(&this);
        }

        /// Nobody waits any more: ends the question.
        void abandon()
        {
            abandoned = true;
            if (fiber !is null)
                interruptFiber(fiber, Interrupt(InterruptKind.cancelled));
        }

        /// The asking fiber.
        static void run(ref Ticket ticket)
        {
            auto f = ticket.flight;
            if (f.abandoned)
                return;
            f.fiber = f.cache._scope._exec.currentContext();
            f.status = f.resolver.lookup(f.name, f.family, f.result);
            f.fiber = null;
            f.finished = true;
            if (auto cache = f.cache)
            {
                cache.land(f);
                if (!f.status.hasError)
                    cache.store(f.name, f.family, f.result);
            }
            f.landed.close();
        }
    }

    /// The asking fiber's share of a flight.
    static struct Ticket
    {
        @disable this(this);

        Flight* flight;

        ~this()
        {
            if (flight !is null)
                flight.release();
        }
    }

    /// Takes `flight` off the list, so that nobody joins it any more.
    void land(Flight* flight)
    {
        flight.cache = null;
        for (auto p = (() @trusted => &_flights)(); *p !is null; p = (() @trusted => &(*p).next)())
            if (*p is flight)
            {
                *p = flight.next;
                return;
            }
    }

    R _resolver;
    Sc* _scope;
    Clk _clock;
    Entry* _newest, _oldest;
    uint _count;
    Flight* _flights;
}

/// Makes a cache in front of `resolver`; see $(LREF CachingResolver).
CachingResolver!(R, Sc, Clk) cachingResolver(R, Sc, Clk)(R resolver, ref Sc questions, Clk clock)
    => CachingResolver!(R, Sc, Clk)(resolver, (() @trusted => &questions)(), clock);

// ── the simulated resolver ──────────────────────────────────────────────────

/**
A resolver that answers from a script, in virtual time. Values of this type are
handles: copies share one script. A name that the script does not know does not
exist.
*/
struct SimResolver(W)
if (isTimedWaker!W)
{
    /// The name of the capability.
    enum string capName = "resolver";

    /// A delay that never ends.
    enum Duration never = Duration.max;

    /// Constructs over the executor's park/wake view.
    this(W waker) @safe nothrow
    {
        _book = new Book;
        _book.waker = waker;
    }

    /// Answers `host` with `addresses`, which may be none, after `delay`.
    void answer(string host, AddressFamily family, const(SockAddr)[] addresses,
        Duration delay = Duration.zero, Duration ttl = Duration.zero) @safe nothrow
    {
        set(Script(host, family, addresses, false, ErrorKind.other, delay, ttl));
    }

    /// Fails for `host` with `kind` after `delay`.
    void fail(string host, AddressFamily family, ErrorKind kind, Duration delay = Duration.zero)
        @safe nothrow
    {
        set(Script(host, family, null, true, kind, delay));
    }

    /// The operation of the capability.
    IoResult!void lookup(in char[] host, AddressFamily family, ref LookupResult result) @safe nothrow
    {
        ++_book.lookups;
        result.clear();
        auto waker = &_book.waker;
        auto handle = waker.prepare();
        if (waker.interrupted(handle))
            return interrupted();
        foreach (ref const s; _book.scripts)
            if (s.host == host && s.family == family)
            {
                const script = s;
                if (script.delay > Duration.zero)
                {
                    if (script.delay != never)
                        waker.wakeAt(handle, waker.now + script.delay);
                    ++_book.running;
                    const woken = waker.park(handle) == ParkResult.woken;
                    --_book.running;
                    waker.withdraw(handle);
                    if (!woken)
                        return interrupted();
                }
                if (script.fails)
                    return ioErr!void(script.kind, OpKind.none, 0, IoErrorStage.completion,
                        "scripted failure");
                foreach (a; script.addresses)
                    result.add(a);
                result.ttl = script.ttl;
                return ioOk();
            }
        return ioErr!void(ErrorKind.notFound, OpKind.none, 0, IoErrorStage.completion,
            "no such name");
    }

    /// Questions asked so far.
    uint lookups() const @safe nothrow @nogc => _book.lookups;

    /// Questions that wait for their answer.
    uint running() const @safe nothrow @nogc => _book.running;

private:
    static struct Script
    {
        string host;
        AddressFamily family;
        const(SockAddr)[] addresses;
        bool fails;
        ErrorKind kind;
        Duration delay;
        Duration ttl;
    }

    static struct Book
    {
        W waker;
        Script[] scripts;
        uint lookups, running;
    }

    static IoResult!void interrupted() @safe nothrow @nogc
        => ioErr!void(ECANCELED, OpKind.none, IoErrorStage.completion, "lookup interrupted");

    void set(Script script) @safe nothrow
    {
        foreach (ref s; _book.scripts)
            if (s.host == script.host && s.family == script.family)
            {
                s = script;
                return;
            }
        _book.scripts ~= script;
    }

    Book* _book;
}

// ── tests ───────────────────────────────────────────────────────────────────

@("resolver.classifyHost")
@safe pure nothrow @nogc unittest
{
    static void check(in char[] host, HostKind kind)
    {
        SockAddr literal;
        assert(classifyHost(host, literal) == kind);
        assert((kind == HostKind.literal) == literal.isIp);
    }

    static immutable string[8] names = ["example.com", "example.com.", "a", "xn--nxasmq6b",
        "1.example", "0x7f.example", "localhost.example", "_dmarc.example.com"];
    foreach (n; names)
        check(n, HostKind.name);
    static immutable string[6] literals = ["127.0.0.1", "127.0.0.1.", "::1", "2001:db8::7",
        "0.0.0.0", "::ffff:10.0.0.1"];
    foreach (l; literals)
        check(l, HostKind.literal);
    static immutable string[5] locals = ["localhost", "LocalHost", "localhost.", "a.localhost",
        "b.a.LOCALHOST."];
    foreach (l; locals)
        check(l, HostKind.localhost);
    static immutable string[19] refused = ["", ".", "..", "a..", "127.1", "2130706433",
        "0x7f000001", "0X7f.1", "1.2.3.4.5", "example.123", "example.0xff", "[::1]", "::1.",
        "::1%lo", "fe80::1%25eth0", "a b", "a\0b", "exam:ple", "a\n"];
    foreach (r; refused)
        check(r, HostKind.invalid);

    char[maxHostName + 2] tooLong = 'a';
    check(tooLong[0 .. maxHostName], HostKind.name);
    tooLong[maxHostName] = '.';
    check(tooLong[0 .. maxHostName + 1], HostKind.name);
    tooLong[maxHostName] = 'a';
    check(tooLong[0 .. maxHostName + 1], HostKind.invalid);
}

version (unittest)
{
    import core.time : msecs;
    import sparkles.event_horizon.clock : TestClock;
    import sparkles.event_horizon.schedule : race;
    import sparkles.event_horizon.scope_ : withDeadline, withScope;
    import sparkles.event_horizon.testing : advanceAndSettle, TestSched;

    private alias Resolver = SimResolver!(TestSched.Waker);
    private alias Clock = TestClock!(TestSched.Waker);

    /// Runs `body_` on a fiber in virtual time and checks what it leaves.
    private void simulated(scope void delegate(ref TestSched, ref Resolver, ref Clock) body_)
    {
        TestSched sched;
        auto resolver = Resolver(sched.waker());
        auto clock = Clock(sched.waker());
        bool done;
        sched.run(() { body_(sched, resolver, clock); done = true; });
        advanceAndSettle(sched, clock);
        assert(done, "the test did not reach its end");
        assert(resolver.running == 0 && sched.liveFibers == 0);
    }

    static assert(isResolver!Resolver);
}

@("resolver.resolveHost.asksOnlyForNames")
@system unittest
{
    simulated((ref sched, ref resolver, ref clock) {
        const v4 = ipv4("192.0.2.1", 0), v6 = ipv6("2001:db8::1", 0);
        resolver.answer("two.example", AddressFamily.ipv4, [v4, v4], 5.msecs);
        resolver.answer("two.example", AddressFamily.ipv6, null);
        LookupResult found;

        assert(!resolveHost(resolver, "192.0.2.1", AddressFamily.ipv4, found).hasError);
        assert(found.addresses[] == [v4]);
        assert(!resolveHost(resolver, "192.0.2.1", AddressFamily.ipv6, found).hasError);
        assert(found.addresses.length == 0, "a literal of the other family");
        assert(!resolveHost(resolver, "db.localhost", AddressFamily.ipv6, found).hasError);
        assert(found.addresses[] == [ipv6("::1", 0)]);
        foreach (refused; ["127.1", "0x7f000001", "2130706433", "::1%lo"])
            assert(resolveHost(resolver, refused, AddressFamily.ipv4, found).error.kind
                == ErrorKind.invalidArgument);
        assert(resolver.lookups == 0);

        const start = clock.now;
        assert(!resolveHost(resolver, "two.example", AddressFamily.ipv4, found).hasError);
        assert(found.addresses[] == [v4, v4] && clock.now - start == 5.msecs);
        assert(!resolveHost(resolver, "two.example", AddressFamily.ipv6, found).hasError);
        assert(found.addresses.length == 0, "no address of that family is no failure");
        assert(resolveHost(resolver, "none.example", AddressFamily.ipv6, found).error.kind
            == ErrorKind.notFound);
        assert(resolver.lookups == 3);
    });
}

@("resolver.LookupResult.countsWhatDoesNotFit")
@safe pure nothrow @nogc unittest
{
    LookupResult r;
    foreach (i; 0 .. 20)
        r.add(ipv4("192.0.2.1", 0));
    assert(r.addresses.length == 16 && r.dropped == 4);
    r.clear();
    assert(r.addresses.length == 0 && r.dropped == 0);
}

@("resolver.cache.keepsAnswersAndNoFailures")
@system unittest
{
    simulated((ref sched, ref resolver, ref clock) {
        const v4 = ipv4("192.0.2.1", 0);
        resolver.answer("a.example", AddressFamily.ipv4, [v4], 1.msecs);
        resolver.answer("short.example", AddressFamily.ipv4, [v4], ttl: 2.seconds);
        resolver.fail("down.example", AddressFamily.ipv4, ErrorKind.unavailable);
        auto outcome = withScope!((ref sc) {
            auto cache = cachingResolver(resolver, sc, clock);
            static assert(isResolver!(typeof(cache)));
            LookupResult found;
            const start = clock.now;
            void ask(string name, uint lookups)
            {
                assert(!cache.lookup(name, AddressFamily.ipv4, found).hasError);
                assert(found.addresses[] == [v4]);
                assert(resolver.lookups == lookups);
            }

            ask("a.example", 1);
            assert(clock.now - start == 1.msecs);
            clock.sleep(9.seconds);
            ask("A.Example", 1); // names have no case
            clock.sleep(2.seconds);
            ask("a.example", 2); // older than ten seconds

            ask("short.example", 3);
            assert(found.ttl == 2.seconds);
            clock.sleep(1900.msecs);
            ask("short.example", 3);
            clock.sleep(200.msecs);
            ask("short.example", 4); // its own time to live was shorter

            foreach (i; 5 .. 7)
            {
                assert(cache.lookup("down.example", AddressFamily.ipv4, found).error.kind
                    == ErrorKind.unavailable);
                assert(resolver.lookups == i);
            }
            assert(cache.length == 2);
        })(sched);
        assert(!outcome.hasError);
    });
}

@("resolver.cache.dropsTheOldest")
@system unittest
{
    import std.conv : text;

    simulated((ref sched, ref resolver, ref clock) {
        foreach (i; 0 .. 257)
            resolver.answer(text("h", i, ".example"), AddressFamily.ipv6, null);
        auto outcome = withScope!((ref sc) {
            auto cache = cachingResolver(resolver, sc, clock);
            LookupResult found;
            foreach (i; 0 .. 257)
                assert(!cache.lookup(text("h", i, ".example"), AddressFamily.ipv6, found).hasError);
            assert(cache.length == 256 && resolver.lookups == 257);
            cast(void) cache.lookup("h1.example", AddressFamily.ipv6, found);
            assert(resolver.lookups == 257, "the second oldest is still there");
            cast(void) cache.lookup("h0.example", AddressFamily.ipv6, found);
            assert(resolver.lookups == 258, "the oldest had to go");
        })(sched);
        assert(!outcome.hasError);
    });
}

/// Ten callers share one question, and the one that asked it first gives up.
@("resolver.cache.oneQuestionForManyCallers")
@system unittest
{
    simulated((ref sched, ref resolver, ref clock) {
        const v4 = ipv4("192.0.2.1", 0);
        resolver.answer("a.example", AddressFamily.ipv4, [v4], 50.msecs);
        const start = clock.now;
        auto outcome = withScope!((ref sc) {
            auto cache = cachingResolver(resolver, sc, clock);
            uint answered;
            auto all = withScope!((ref callers) {
                callers.spawn(() {
                    auto first = withDeadline!((ref inner) {
                        LookupResult found;
                        assert(cache.lookup("a.example", AddressFamily.ipv4, found).error.kind
                            == ErrorKind.cancelled);
                        assert(clock.now - start == 10.msecs);
                    })(sched, 10.msecs);
                    assert(first.hasError);
                });
                foreach (_; 0 .. 9)
                    callers.spawn(() {
                        clock.sleep(5.msecs);
                        LookupResult found;
                        assert(!cache.lookup("a.example", AddressFamily.ipv4, found).hasError);
                        assert(found.addresses[] == [v4] && clock.now - start == 50.msecs);
                        ++answered;
                    });
            })(sched);
            assert(!all.hasError);
            assert(answered == 9 && resolver.lookups == 1);
        })(sched);
        assert(!outcome.hasError);
    });
}

/// The last caller that gives up ends the question, and so may the cache.
@("resolver.cache.endsBeforeItsQuestion")
@system unittest
{
    simulated((ref sched, ref resolver, ref clock) {
        resolver.answer("mute.example", AddressFamily.ipv4, null, Resolver.never);
        resolver.answer("late.example", AddressFamily.ipv4, null);
        auto outcome = withScope!((ref sc) {
            {
                auto cache = cachingResolver(resolver, sc, clock);
                LookupResult found;
                auto given = withDeadline!((ref inner) {
                    assert(cache.lookup("mute.example", AddressFamily.ipv4, found).error.kind
                        == ErrorKind.cancelled);
                    // Nobody joins a question that is ending.
                    assert(cache._flights is null);
                })(sched, 10.msecs);
                assert(given.hasError && given.error.isTimeout);
            }
            // The cache is gone while the asking fiber may still have to end.
        })(sched);
        assert(!outcome.hasError);
        assert(resolver.lookups == 1);
    });
}

/// A question that no fiber can take fails and leaves the scope alone.
@("resolver.cache.withoutAFiber")
@system unittest
{
    import sparkles.event_horizon.sched : Sched, schedOrSkip, SchedOptions;
    import sparkles.event_horizon.live : RingClock;

    static struct Silent
    {
        enum string capName = "resolver";
        IoResult!void lookup(in char[], AddressFamily, ref LookupResult) @safe nothrow @nogc
            => ioOk();
    }

    Sched s;
    schedOrSkip(s, SchedOptions(maxFibers: 1));
    auto r = s.run(() {
        auto outcome = withScope!((ref sc) {
            auto cache = cachingResolver(Silent(), sc, RingClock(&s));
            LookupResult found;
            assert(cache.lookup("a.example", AddressFamily.ipv4, found).error.kind
                == ErrorKind.resourceExhausted);
        })(s);
        assert(!outcome.hasError, "the scope of the questions has not failed");
    });
    assert(!r.hasError);
}
