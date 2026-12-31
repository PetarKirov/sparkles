/**
The resolver of the operating system (networking.md EHN21): `getaddrinfo`, which
alone agrees with the rest of the machine about its hosts file, search list,
encrypted DNS and VPN rules. It blocks and cannot be cancelled, so it runs on a
$(LREF DetachedPool) of its own, and a caller that gives up leaves it behind.

$(B Loop-side module.)
*/
module sparkles.event_horizon.system_resolver;

import sparkles.event_horizon.address : AddressFamily, SockAddr;
import sparkles.event_horizon.detached_pool : DetachedPool;
import sparkles.event_horizon.errors : ErrorKind, IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.event_horizon.resolver : isResolver, LookupResult, maxHostName;

version (Windows)
{
    import core.sys.windows.winsock2 : addrinfo, AF_INET, AF_INET6, freeaddrinfo, getaddrinfo,
        SOCK_STREAM;
}
else
{
    import core.sys.posix.netdb : addrinfo, freeaddrinfo, getaddrinfo;
    import core.sys.posix.sys.socket : AF_INET, AF_INET6, SOCK_STREAM;
}

/**
The `resolver` capability over `getaddrinfo`. All values share the workers of the
process: at most 16 questions run and at most 64 wait, and the next one fails
with `resourceExhausted`. Use it through `resolveHost`, which keeps away what the
system would misread as an address, and usually behind a `CachingResolver`.
*/
struct SystemResolver
{
    /// The name of the capability.
    enum string capName = "resolver";

    /// The operation of the capability.
    IoResult!void lookup(in char[] host, AddressFamily family, ref LookupResult result)
        @trusted nothrow @nogc
        => lookupWith(workers, &getaddrinfo, host, family, result);
}

static assert(isResolver!SystemResolver);

private:

/// The workers live as long as the process, because an abandoned lookup may.
__gshared DetachedPool workers = DetachedPool(maxWorkers: 16, maxWaiting: 64);

/// The system's function, or a test's.
alias Ask = typeof(&getaddrinfo);

/// One question with its answer; it owns all that the worker touches.
struct Question
{
    Ask ask;
    char[maxHostName + 2] host; // with its trailing dot and a NUL
    AddressFamily family;
    LookupResult answer;
    int failure;    // of `getaddrinfo`
    int systemCode; // `errno`, when the failure says to look there

    static void work(ref Question q) nothrow @nogc
    {
        addrinfo hints;
        hints.ai_family = q.family == AddressFamily.ipv6 ? AF_INET6 : AF_INET;
        hints.ai_socktype = SOCK_STREAM; // each address once, not once per type
        addrinfo* found;
        q.failure = q.ask(q.host.ptr, null, &hints, &found);
        if (q.failure != 0)
        {
            version (Posix)
            {
                import core.stdc.errno : errno;

                q.systemCode = errno;
            }
            return;
        }
        for (auto a = found; a !is null; a = a.ai_next)
        {
            if (a.ai_addrlen > SockAddr.init.storage.length)
                continue;
            SockAddr address;
            address.storage[0 .. a.ai_addrlen] = (cast(const(ubyte)*) a.ai_addr)[0 .. a.ai_addrlen];
            address.len = cast(uint) a.ai_addrlen;
            if (address.family == q.family)
                q.answer.add(address);
        }
        freeaddrinfo(found);
    }
}

IoResult!void lookupWith(ref DetachedPool pool, Ask ask, in char[] host, AddressFamily family,
    ref LookupResult result) @system nothrow @nogc
in (family == AddressFamily.ipv4 || family == AddressFamily.ipv6)
{
    result.clear();
    Question q;
    if (host.length == 0 || host.length >= q.host.length)
        return ioErr!void(ErrorKind.invalidArgument, OpKind.none, 0, IoErrorStage.submit,
            "not a host name");
    foreach (i, c; host)
    {
        if (c == '\0')
            return ioErr!void(ErrorKind.invalidArgument, OpKind.none, 0, IoErrorStage.submit,
                "a NUL in a host name");
        q.host[i] = c;
    }
    q.host[host.length] = '\0';
    q.family = family;
    q.ask = ask;

    auto ran = pool.run(q, &Question.work);
    if (ran.hasError)
        return ran;
    if (q.failure != 0)
        return outcomeOf(q.failure, q.systemCode);
    result = q.answer;
    return ioOk();
}

/// What a failure of `getaddrinfo` means: a name without an address of the
/// family is no failure (EHN19).
IoResult!void outcomeOf(int failure, int systemCode) @safe nothrow @nogc
{
    static IoResult!void fail(ErrorKind kind, int code, string context)
        => ioErr!void(kind, OpKind.none, code, IoErrorStage.completion, context);

    // The names are not in every C binding, and their numbers differ.
    version (Windows)
        enum { noData = 11_004, noFamily = 10_047, noName = 11_001, again = 11_002,
            failed = 11_003, memory = 8, system = int.min }
    else
    {
        version (CRuntime_Glibc)
            enum bool negative = true;
        else version (CRuntime_Musl)
            enum bool negative = true;
        else
            enum bool negative = false; // the BSD numbers, which macOS and Android share

        static if (negative)
            enum { noData = -5, noFamily = -9, noName = -2, again = -3, failed = -4, memory = -10,
                system = -11 }
        else
            enum { noData = 7, noFamily = 1, noName = 8, again = 2, failed = 4, memory = 6,
                system = 11 }
    }

    // Two systems do not tell whether a name does not exist or only has no such
    // address: Android says `noData` to both, and macOS `noName`, the only one
    // of the two that its Libinfo ever returns.
    version (OSX)
        enum bool noNameMayExist = true;
    else
        enum bool noNameMayExist = false;

    switch (failure)
    {
        case noData, noFamily:
            return ioOk();
        case noName:
            return noNameMayExist ? ioOk() : fail(ErrorKind.notFound, failure, "no such name");
        case again, failed:
            return fail(ErrorKind.unavailable, failure, "the name service did not answer");
        case memory:
            return fail(ErrorKind.resourceExhausted, failure, "no memory for the lookup");
        case system:
        {
            import sparkles.event_horizon.errors : ioError;

            auto e = ioError(systemCode, OpKind.none, IoErrorStage.completion, "getaddrinfo");
            // The C library could not reach the service it asks.
            if (e.kind == ErrorKind.connectionRefused || e.kind == ErrorKind.unreachable
                || e.kind == ErrorKind.timedOut || e.kind == ErrorKind.connectionReset)
                e.kind = ErrorKind.unavailable;
            return ioErr!void(e);
        }
        default:
            return fail(ErrorKind.other, failure, "getaddrinfo");
    }
}

// ── tests ───────────────────────────────────────────────────────────────────

version (unittest)
{
    import core.atomic : atomicLoad, atomicOp;
    import core.time : MonoTime, msecs, seconds;

    import sparkles.base.sync : ManualResetEvent;
    import sparkles.event_horizon.blocking_pool : BlockingPool;
    import sparkles.event_horizon.io : sleep;
    import sparkles.event_horizon.resolver : resolveHost;
    import sparkles.event_horizon.sched : Sched, schedOrSkip;
    import sparkles.event_horizon.scope_ : withDeadline, withScope;
}

@("systemResolver.outcomeOf")
@safe nothrow unittest
{
    version (Windows)
        static immutable int[5] codes = [11_004, 11_001, 11_002, 11_003, 8];
    else version (CRuntime_Glibc)
        static immutable int[5] codes = [-5, -2, -3, -4, -10];
    else version (CRuntime_Musl)
        static immutable int[5] codes = [-5, -2, -3, -4, -10];
    else
        static immutable int[5] codes = [7, 8, 2, 4, 6];

    assert(!outcomeOf(codes[0], 0).hasError, "the name has no such address");
    version (OSX)
        assert(!outcomeOf(codes[1], 0).hasError);
    else
        assert(outcomeOf(codes[1], 0).error.kind == ErrorKind.notFound);
    assert(outcomeOf(codes[2], 0).error.kind == ErrorKind.unavailable);
    assert(outcomeOf(codes[3], 0).error.kind == ErrorKind.unavailable);
    assert(outcomeOf(codes[4], 0).error.kind == ErrorKind.resourceExhausted);
    assert(outcomeOf(12_345, 0).error.kind == ErrorKind.other);

    // The numbers agree with the binding where it has the names.
    version (Posix)
    {
        import core.stdc.errno : ECONNREFUSED, EMFILE;
        import core.sys.posix.netdb : EAI_AGAIN, EAI_FAIL, EAI_MEMORY, EAI_NONAME, EAI_SYSTEM;

        assert(codes[1 .. $] == [EAI_NONAME, EAI_AGAIN, EAI_FAIL, EAI_MEMORY]);
        assert(outcomeOf(EAI_SYSTEM, ECONNREFUSED).error.kind == ErrorKind.unavailable);
        assert(outcomeOf(EAI_SYSTEM, EMFILE).error.code == EMFILE);
    }
}

/// The system knows `localhost`, and answers for one family at a time.
@("systemResolver.lookup.localhost")
@system unittest
{
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        SystemResolver resolver;
        LookupResult found;
        auto v4 = resolver.lookup("localhost", AddressFamily.ipv4, found);
        assert(!v4.hasError && found.addresses.length > 0 && found.dropped == 0);
        foreach (a; found.addresses[])
            assert(a.family == AddressFamily.ipv4 && a.port == 0 && a.ipBytes[0] == 127);
        auto v6 = resolver.lookup("localhost", AddressFamily.ipv6, found);
        foreach (a; found.addresses[]) // a machine without IPv6 has none
            assert(a.family == AddressFamily.ipv6 && a.port == 0);

        assert(resolver.lookup("a\0b", AddressFamily.ipv4, found).error.kind
            == ErrorKind.invalidArgument);

        // RFC 6761 reserves the name: it exists nowhere. Without a network the
        // system says that it could not ask.
        auto none = resolveHost(resolver, "no-such-host.invalid", AddressFamily.ipv4, found);
        assert(found.addresses.length == 0);
        assert(!none.hasError || none.error.kind == ErrorKind.notFound
            || none.error.kind == ErrorKind.unavailable);
    });
    assert(!r.hasError);
}

/// A name service that does not answer: the loop goes on, callers leave at
/// their deadline, and the 81st question is refused.
@("systemResolver.lookup.stuckNameService")
@system unittest
{
    static __gshared DetachedPool pool = DetachedPool(16, 64);
    static __gshared ManualResetEvent answers;
    static shared uint asked;

    extern (C) static int stuck(const(char)* host, const(char)*, const(addrinfo)*, addrinfo** found)
        nothrow @nogc
    {
        atomicOp!"+="(asked, 1);
        answers.wait();
        version (CRuntime_Glibc)
            return -3;
        else version (CRuntime_Musl)
            return -3;
        else version (Windows)
            return 11_002;
        else
            return 2;
    }

    // The binding's type differs per system in attributes and const.
    auto ask = cast(Ask) &stuck;
    Sched s;
    schedOrSkip(s);
    auto r = s.run(() {
        const start = MonoTime.currTime;
        uint left;
        auto outcome = withScope!((ref sc) {
            foreach (_; 0 .. 80)
                sc.spawn(() {
                    auto given = withDeadline!((ref inner) {
                        LookupResult found;
                        assert(lookupWith(pool, ask, "a.example", AddressFamily.ipv4, found)
                            .error.kind == ErrorKind.cancelled);
                    })(s, 100.msecs);
                    assert(given.error.isTimeout);
                    ++left;
                });
            while (pool.inFlight < 80)
                cast(void) sleep(s, 1.msecs);

            // The pool that file operations use is another one (EHN21).
            BlockingPool files;
            assert(!BlockingPool.create(files, 1).hasError);
            scope (exit)
                files.shutdown();
            bool worked;
            assert(!files.run(s, (void* p) { *cast(bool*) p = true; }, &worked).hasError);
            assert(worked && left == 0);

            LookupResult found;
            assert(lookupWith(pool, ask, "b.example", AddressFamily.ipv4, found).error.kind
                == ErrorKind.resourceExhausted);
        })(s);
        assert(!outcome.hasError && left == 80);
        assert(MonoTime.currTime - start < 2.seconds);
        // Those that waited have left the queue; the running ones cannot.
        assert(pool.inFlight == 16 && atomicLoad(asked) == 16);

        // A caller that waits long enough gets the late answer.
        answers.set();
        while (pool.inFlight > 0)
            cast(void) sleep(s, 1.msecs);
        LookupResult found;
        assert(lookupWith(pool, ask, "a.example", AddressFamily.ipv4, found).error.kind
            == ErrorKind.unavailable);
    });
    assert(!r.hasError);
}
