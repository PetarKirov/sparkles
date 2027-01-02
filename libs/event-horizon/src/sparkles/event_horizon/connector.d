/**
Connecting to a host by name (networking.md §6): looks the name up in both
families, applies the caller's address filter, races the addresses, and returns
the first connection that is ready.

The decisions are those of `connect_racer`; this module carries them out over
the `net`, `resolver` and `clock` capabilities, on a real network and on a
simulated one alike.

$(B Effects-side module): imports no ring, loop or scheduler.
*/
module sparkles.event_horizon.connector;

import core.lifetime : emplace, move;
import core.memory : GC, pureFree, pureMalloc;
import core.stdc.errno : ECANCELED;
import core.time : Duration, MonoTime;

import sparkles.base.expected : Expected, err, ok;

import sparkles.event_horizon.address : AddressFamily, SockAddr;
import sparkles.event_horizon.admission : Admission;
import sparkles.event_horizon.capability : hasDeadlineTimer, isFiberExecutor, SpawnOptions;
import sparkles.event_horizon.cause : CancelContext, cancelTree, Cause, Interrupt, InterruptKind,
    interruptRequested;
import sparkles.event_horizon.clock : isClock, timeUntil;
import sparkles.event_horizon.connect_racer;
import sparkles.event_horizon.errors : ErrorKind, IoError, ioError, IoErrorStage, IoResult,
    NoGcHook, OpKind, ioOk;
import sparkles.event_horizon.net : isNet, StreamOptions;
import sparkles.event_horizon.resolver : classifyHost, HostKind, isResolver, LookupResult,
    resolveHost;
import sparkles.event_horizon.scope_ : withDeadline, withScope;

/// How to connect. The defaults are those of the specification.
struct ConnectOptions
{
    RaceConfig race;      /// the delays and the deadline
    StreamOptions stream; /// of every attempt's socket
}

/// Why no connection was made (EHN31). `E` is the error of the ready function.
struct ConnectFailure(E)
{
    /// The phase that failed, and what became of the addresses.
    RaceReport report;

    /// The first error: of the ready function, else of an attempt, else of a lookup, else
    /// the reason the race ended for. Valid unless `fromReady`.
    IoError error;

    /// The error came from the ready function; it is `readyError`.
    bool fromReady;

    /// ditto
    E readyError;
}

/// The filter that refuses no address.
struct AnyAddress
{
    /// Whether an attempt may be made on `address`.
    bool opCall(in SockAddr address) const @safe pure nothrow @nogc => true;
}

/// The ready function of plain transport: the connected stream is ready.
struct StreamReady(S)
{
    /// Hands the stream back.
    IoResult!S opCall(S stream) const => ioOk(move(stream));
}

/**
Connects to `port` of `host`, a name or a literal address, and returns what
`ready` made of the first stream that it could make ready.

`ready` takes a connected stream and returns the caller's connection, for example
after a TLS handshake (EHN29). It runs on a fiber of its own, several at a time.
It must stop when its fiber is interrupted, as every operation on a stream does,
and its connection must release what it holds when it is destroyed.

`allow` sees every address, with its port, before a socket is made for it (EHN30).

When the function returns, no attempt runs and no loser is open (EHN28). If the
caller's scope is cancelled meanwhile, the error's kind is `cancelled`.
*/
template connectHost(X, N, R, Clk, Ready, Allow)
if (isFiberExecutor!X && hasDeadlineTimer!X && isNet!N && isResolver!R && isClock!Clk)
{
    private alias Result = typeof(Ready.init(N.Stream.init));
    static if (is(Result == Expected!(C_, E_, NoGcHook), C_, E_))
    {
        private alias C = C_;
        private alias E = E_;
    }
    else
        static assert(false, "a ready function returns an `Expected` with `NoGcHook`");

    Expected!(C, ConnectFailure!E, NoGcHook) connectHost(ref X exec, ref N net, ref R resolver,
        ref Clk clock, in char[] host, ushort port, auto ref Ready ready, auto ref Allow allow,
        ConnectOptions options = ConnectOptions.init)
    {
        alias Race = ConnectRace!(X, N, R, Ready, C, E);

        ConnectFailure!E failure;
        auto race = Race.make((() @trusted => &exec)(), (() @trusted => &net)(),
            (() @trusted => &resolver)(), (() @trusted => &ready)(), clock.now, options);
        if (race is null)
        {
            failure.error = IoError(ErrorKind.resourceExhausted, 0, OpKind.connect,
                IoErrorStage.submit, "no memory to connect");
            return err!(C, NoGcHook)(failure);
        }
        scope (exit)
            race.dispose();
        // The race ends before the caller's string does.
        (() @trusted { race.host = host; })();

        auto outcome = withScope!((ref sc) { race.drive(sc, clock, port, allow); })(exec);
        if (outcome.hasError && outcome.error.kind == Cause!IoError.Kind.die)
        {
            // A ready function, a filter or a capability broke: its defect is the
            // caller's.
            auto defect = outcome.error.defect;
            static if (is(typeof(() nothrow { cast(void) ready(N.Stream.init); })))
                throw (() @trusted => cast(Error) defect)();
            else
                throw defect;
        }
        if (race.won)
            return ok!(ConnectFailure!E, NoGcHook)(move(race.attempts[race.winner].connection));
        race.explain(failure);
        return err!(C, NoGcHook)(failure);
    }
}

/// ditto — for plain transport.
IoStreamResult!N connectHost(X, N, R, Clk)(ref X exec, ref N net, ref R resolver, ref Clk clock,
    in char[] host, ushort port, ConnectOptions options = ConnectOptions.init)
if (isFiberExecutor!X && isNet!N)
    => connectHost(exec, net, resolver, clock, host, port, StreamReady!(N.Stream).init, AnyAddress.init,
        options);

/// What `connectHost` returns without a ready function.
alias IoStreamResult(N) = Expected!(N.Stream, ConnectFailure!IoError, NoGcHook);

/// One call of `connectHost`: everything its fibers touch, in one block on the C
/// heap, because it is too large for the stack of a fiber.
private struct ConnectRace(X, N, R, Ready, C, E)
{
    @disable this(this);

    X* exec;
    N* net;
    R* resolver;
    Ready* ready;
    const(char)[] host;
    ConnectOptions options;
    ConnectRacer racer;

    /// The node of every child. Cancelling it leaves the caller alone.
    CancelContext children;

    /// Free exactly while something has happened that the driver has not been
    /// `told`; it holds the unit otherwise.
    Admission news;
    bool told; /// ditto

    Lookup[2] lookups;
    Attempt[maxRunningAttempts] attempts;
    size_t winner; // index in `attempts`, once `won`
    bool won, interrupted;

    /// The first errors, of the lookups and of the attempts.
    bool lookupFailed, attemptFailed, attemptFromReady;
    IoError lookupError, attemptError;
    E readyError;

    static ConnectRace* make(X* exec, N* net, R* resolver, Ready* ready, MonoTime now,
        ConnectOptions options)
    {
        auto race = (() @trusted {
            auto r = cast(ConnectRace*) pureMalloc(ConnectRace.sizeof);
            if (r !is null)
            {
                emplace(r);
                emplace(&r.news, 1, 1);
                // A stream or a connection may be the only reference to memory
                // of the collector.
                GC.addRange(r, ConnectRace.sizeof);
            }
            return r;
        })();
        if (race is null)
            return null;
        race.exec = exec;
        race.net = net;
        race.resolver = resolver;
        race.ready = ready;
        race.options = options;
        race.racer = ConnectRacer(now, options.race);
        return race;
    }

    /// Closes what the losers hold, and frees the race.
    void dispose()
    {
        destroy!false(this);
        (() @trusted { GC.removeRange(&this); pureFree(&this); })();
    }

    /// Runs the race on the caller's fiber until it is decided.
    void drive(Sc, Clk, Allow)(ref Sc sc, ref Clk clock, ushort port, ref Allow allow)
    {
        (() @trusted => sc.node.addChild(&children))();
        // Whatever still runs when the race is over has nobody to run for.
        scope (exit)
            (() @trusted => cancelTree(&children, Interrupt(InterruptKind.raceLost)))();

        startLookups(sc);
        for (;;)
        {
            const now = clock.now;
            learn(now, port, allow);
            for (;;)
            {
                const action = racer.next(now);
                if (action.kind == RaceAction.Kind.succeed)
                {
                    winner = placeOf(action.attempt);
                    won = true;
                    return;
                }
                if (action.kind == RaceAction.Kind.fail)
                    return;
                if (action.kind == RaceAction.Kind.cancel)
                {
                    const loser = placeOf(action.attempt);
                    (() @trusted => cancelTree(&attempts[loser].node,
                        Interrupt(InterruptKind.raceLost)))();
                    continue;
                }
                if (interruptRequested(*exec.currentContext()))
                {
                    interrupted = true;
                    return;
                }
                if (action.kind == RaceAction.Kind.wait)
                {
                    pause(timeUntil(action.until, now));
                    break;
                }
                start(sc, action);
            }
        }
    }

    /// Waits for news, but not longer than `limit`, and lets everybody who was
    /// woken in the same turn act first (EHN28).
    private void pause(Duration limit)
    {
        cast(void) withDeadline!((ref sc) {
            if (news.acquire(*exec).hasError && told)
                cast(void) news.tryAcquire(); // it came together with the interrupt
        })(*exec, limit);
        told = false;
        exec.wake(exec.currentContext());
        exec.park();
    }

    /// Ends the driver's pause.
    private void tell()
    {
        if (told)
            return;
        told = true;
        news.release();
    }

    private void startLookups(Sc)(ref Sc sc)
    {
        SockAddr literal;
        const asks = classifyHost(host, literal) == HostKind.name;
        foreach (i, ref l; lookups)
        {
            l.race = (() @trusted => &this)();
            l.family = i == 0 ? AddressFamily.ipv6 : AddressFamily.ipv4;
            if (!asks)
                l.run(); // it waits for nobody
            else if (!sc.tryAttach((() @trusted => &children)(), (() @trusted => &l.run)(),
                    SpawnOptions.init))
            {
                l.status = noFiber!void();
                l.done = true;
            }
        }
    }

    private void start(Sc)(ref Sc sc, in RaceAction action)
    {
        size_t place;
        while (place < attempts.length && attempts[place].state != Attempt.State.free)
            ++place;
        assert(place < attempts.length, "the racer runs more attempts than there is room for");
        auto a = (() @trusted => &attempts[place])();
        a.race = (() @trusted => &this)();
        a.number = action.attempt;
        a.address = action.address;
        a.state = Attempt.State.running;
        a.unseen = false;
        a.node = CancelContext.init;
        (() @trusted => children.addChild(&a.node))();
        if (sc.tryAttach((() @trusted => &a.node)(), (() @trusted => &a.run)(), SpawnOptions.init))
            return;
        a.fail(noFiber!void().error);
        settle(*a);
    }

    private static IoResult!T noFiber(T)()
        => err!(T, NoGcHook)(IoError(ErrorKind.resourceExhausted, 0, OpKind.connect,
            IoErrorStage.submit, "no fiber to connect"));

    /// Tells the racer all that has happened.
    private void learn(Allow)(MonoTime now, ushort port, ref Allow allow)
    {
        foreach (ref l; lookups)
        {
            if (!l.done || l.told)
                continue;
            l.told = true;
            if (l.status.hasError)
            {
                // That the name is unknown says less than any other error.
                if (!lookupFailed || lookupError.kind == ErrorKind.notFound)
                    lookupError = l.status.error;
                lookupFailed = true;
                racer.answered(now, l.family, null);
                continue;
            }
            SockAddr[LookupResult.maxAddresses] allowed = void;
            uint n, refused;
            foreach (ref found; l.result.addresses[])
            {
                const address = found.withPort(port);
                if (allow(address))
                    allowed[n++] = address;
                else
                    ++refused;
            }
            racer.answered(now, l.family, allowed[0 .. n], refused);
        }
        foreach (ref a; attempts)
            if (a.unseen)
            {
                a.unseen = false;
                if (a.state == Attempt.State.connected)
                    racer.connected(now, a.number);
                else if (a.state == Attempt.State.ready)
                    racer.ready(a.number);
                else
                    settle(a);
            }
    }

    /// Takes note of a failed attempt and gives its place back.
    private void settle(ref Attempt a)
    in (a.state == Attempt.State.failed)
    {
        // An address that got as far as the ready function says more than one that
        // refused the connection.
        if (!attemptFailed || a.fromReady && !attemptFromReady)
        {
            attemptFailed = true;
            attemptFromReady = a.fromReady;
            attemptError = a.error;
            readyError = a.readyError;
        }
        ErrorKind kind = a.error.kind;
        if (a.fromReady)
        {
            static if (is(typeof(a.readyError.kind) : ErrorKind))
                kind = a.readyError.kind;
            else
                kind = ErrorKind.other;
        }
        racer.failed(a.number, kind);
        (() @trusted => children.removeChild(&a.node))();
        a.state = Attempt.State.free;
    }

    /// Where attempt `number` is in `attempts`.
    private size_t placeOf(uint number) const
    {
        foreach (i, ref a; attempts)
            if (a.state != Attempt.State.free && a.number == number)
                return i;
        assert(0, "the racer names an attempt that has ended");
    }

    /// Says why the race was lost.
    void explain(ref ConnectFailure!E failure)
    {
        failure.report = racer.report;
        if (interrupted)
        {
            failure.report.phase = failure.report.tried > 0 ? RacePhase.connect : RacePhase.lookup;
            failure.error = ioError(ECANCELED, OpKind.connect, IoErrorStage.completion,
                "connecting was interrupted");
        }
        else if (failure.report.phase == RacePhase.filter)
            failure.error = IoError(ErrorKind.addressRefused, 0, OpKind.connect,
                IoErrorStage.submit, "the filter refused every address");
        else if (attemptFailed)
        {
            failure.fromReady = attemptFromReady;
            failure.error = attemptError;
            failure.readyError = readyError;
        }
        else if (lookupFailed)
            failure.error = lookupError;
        else if (failure.report.phase == RacePhase.deadline)
            failure.error = IoError(ErrorKind.timedOut, 0, OpKind.connect,
                IoErrorStage.completion, "no connection in time");
        else
            failure.error = IoError(ErrorKind.notFound, 0, OpKind.connect,
                IoErrorStage.completion, "the name has no address");
    }

    /// The question for one family.
    static struct Lookup
    {
        ConnectRace* race;
        AddressFamily family;
        LookupResult result;
        IoResult!void status;
        bool done, told;

        void run()
        {
            status = resolveHost(*race.resolver, race.host, family, result);
            done = true;
            race.tell();
        }
    }

    /// One attempt, on a fiber of its own.
    static struct Attempt
    {
        enum State : ubyte
        {
            free,
            running,
            connected,
            ready,
            failed,
        }

        ConnectRace* race;
        CancelContext node;
        uint number;
        State state;
        bool unseen; // the driver has not looked since `state` changed
        bool fromReady;
        SockAddr address;
        IoError error;
        E readyError;
        C connection;

        void run()
        {
            auto stream = race.net.connect(address, race.options.stream);
            if (stream.hasError)
                return fail(stream.error);
            report(State.connected);
            auto made = (*race.ready)(move(stream.value));
            if (made.hasError)
            {
                readyError = made.error;
                fromReady = true;
                return report(State.failed);
            }
            connection = move(made.value);
            report(State.ready);
        }

        void fail(IoError why)
        {
            error = why;
            fromReady = false;
            report(State.failed);
        }

        void report(State now)
        {
            state = now;
            unseen = true;
            race.tell();
        }
    }
}

// ── tests ───────────────────────────────────────────────────────────────────

version (unittest)
{
    import core.time : msecs, seconds;
    import sparkles.event_horizon.address : ipv4, ipv6;
    import sparkles.event_horizon.clock : TestClock;
    import sparkles.event_horizon.resolver : SimResolver;
    import sparkles.event_horizon.sim_net : SimAttempt, SimBehaviour, SimNet;
    import sparkles.event_horizon.testing : advanceAndSettle, TestSched;

    private alias Net = SimNet!(TestSched.Waker);
    private alias Names = SimResolver!(TestSched.Waker);
    private alias Clock = TestClock!(TestSched.Waker);

    /// A world in virtual time. `h.example` has the addresses the test gives it.
    private struct World
    {
        TestSched sched;
        Net net;
        Names names;
        Clock clock;

        /// Runs `body_` on a fiber and checks that it leaves nothing behind.
        void run(scope void delegate(ref World) body_)
        {
            net = Net(sched.waker());
            names = Names(sched.waker());
            clock = Clock(sched.waker());
            bool done;
            Throwable failure;
            sched.run(() {
                try
                    body_(this);
                catch (Throwable t)
                    failure = t;
                done = true;
            });
            advanceAndSettle(sched, clock);
            if (failure !is null)
                throw failure;
            assert(done, "the test did not reach its end");
            assert(sched.liveFibers == 0 && names.running == 0);
            assert(net.openHandles == 0 && net.parkedFibers == 0);
        }

        /// How address number `i` of a family answers.
        void answers(SockAddr at, SimBehaviour.Kind kind, int after = 0)
        {
            net.script(at.withPort(443), SimBehaviour(kind, after.msecs));
        }

        /// The starts of all attempts, in milliseconds.
        int[] starts() const
        {
            int[] all;
            foreach (ref const a; net.attempts)
                all ~= cast(int)(a.startedAt - MonoTime.zero).total!"msecs";
            return all;
        }

        int now() const => cast(int)(clock.now - MonoTime.zero).total!"msecs";
    }

    private enum SockAddr six = ipv6("2001:db8::1", 0), otherSix = ipv6("2001:db8::2", 0),
        four = ipv4("192.0.2.1", 0), otherFour = ipv4("192.0.2.2", 0);
}

@("connector.simulated.scenarios")
@system unittest
{
    alias Kind = SimBehaviour.Kind;
    enum none = -1;
    static struct Case
    {
        string name;
        SockAddr[] v6, v4;
        int sixAt, fourAt;    // when the lookups answer
        Kind sixKind;
        int sixAfter;
        Kind fourKind;
        int fourAfter;
        int[] starts;
        int end;
        SockAddr winner;      // `SockAddr.init`: it fails
        RacePhase phase;
        ErrorKind kind;
        int deadline = 10_000;
    }

    // The table of docs/research/http/name-resolution.md.
    const Case[] table = [
        {name: "IPv6 accepts", [six], [four], 0, 0, Kind.silent, 10, Kind.silent, 10, [0], 10, six},
        {name: "IPv6 is silent", [six], [four], 0, 0, Kind.never, 0, Kind.silent, 10,
            [0, 250], 260, four},
        {name: "IPv6 refuses", [six], [four], 0, 0, Kind.refuse, 5, Kind.silent, 10,
            [0, 5], 15, four},
        {name: "IPv6 is unreachable", [six], [four], 0, 0, Kind.unreachable, 0, Kind.silent, 10,
            [0, 0], 10, four},
        {name: "AAAA soon after A", [six], [four], 20, 0, Kind.silent, 10, Kind.silent, 10,
            [20], 30, six},
        {name: "AAAA too late", [six], [four], 40, 0, Kind.silent, 10, Kind.silent, 10,
            [25], 35, four},
        {name: "AAAA is empty", null, [four], 5, 0, Kind.silent, 10, Kind.silent, 10,
            [5], 15, four},
        {name: "all are silent", [six, otherSix], [four, otherFour], 0, 0, Kind.never, 0,
            Kind.never, 0, [0, 250, 500, 750], 1000, SockAddr.init, RacePhase.deadline,
            ErrorKind.timedOut, 1000},
        {name: "two at once", [six], [four], 0, 0, Kind.silent, 255, Kind.silent, 5,
            [0, 250], 255, six},
        {name: "all refuse", [six], [four], 0, 0, Kind.refuse, 5, Kind.refuse, 7,
            [0, 5], 12, SockAddr.init, RacePhase.connect, ErrorKind.connectionRefused},
        {name: "no address", null, null, 3, 4, Kind.never, 0, Kind.never, 0,
            null, 4, SockAddr.init, RacePhase.lookup, ErrorKind.notFound},
    ];
    foreach (ref const c; table)
    {
        World world;
        world.run((ref w) {
            w.names.answer("h.example", AddressFamily.ipv6, c.v6, c.sixAt.msecs);
            w.names.answer("h.example", AddressFamily.ipv4, c.v4, c.fourAt.msecs);
            foreach (a; c.v6)
                w.answers(a, c.sixKind, c.sixAfter);
            foreach (a; c.v4)
                w.answers(a, c.fourKind, c.fourAfter);
            ConnectOptions options;
            options.race.deadline = c.deadline.msecs;
            auto made = connectHost(w.sched, w.net, w.names, w.clock, "h.example", 443, options);
            assert(w.now == c.end, c.name);
            assert(w.starts == c.starts, c.name);
            assert(made.hasValue == (c.winner != SockAddr.init), c.name);
            if (made.hasValue)
            {
                assert(made.value.peerAddress.value == c.winner.withPort(443), c.name);
                assert(w.net.openHandles == 1, c.name);
                return;
            }
            const failure = made.error;
            assert(!failure.fromReady && failure.report.phase == c.phase, c.name);
            assert(failure.error.kind == c.kind, c.name);
            assert(failure.report.tried == c.starts.length, c.name);
        });
    }
}

@("connector.simulated.filterSeesEveryAddress")
@system unittest
{
    static struct Public
    {
        uint* asked;

        bool opCall(in SockAddr a)
        {
            ++*asked;
            assert(a.port == 443, "the filter sees what will be connected to");
            return a.family == AddressFamily.ipv6 || a.ipBytes[0] != 10;
        }
    }

    const inside = ipv4("10.0.0.1", 0);
    World world;
    world.run((ref w) {
        w.names.answer("mixed.example", AddressFamily.ipv6, null);
        w.names.answer("mixed.example", AddressFamily.ipv4, [inside, four]);
        w.names.answer("inside.example", AddressFamily.ipv6, null);
        w.names.answer("inside.example", AddressFamily.ipv4, [inside, inside]);
        w.names.fail("half.example", AddressFamily.ipv6, ErrorKind.unavailable);
        w.names.answer("half.example", AddressFamily.ipv4, [inside]);
        w.answers(inside, SimBehaviour.Kind.silent);
        w.answers(four, SimBehaviour.Kind.silent);
        uint asked;
        Public filter = {asked: &asked};

        auto to(string host)
            => connectHost(w.sched, w.net, w.names, w.clock, host, 443,
                StreamReady!(Net.Stream).init, filter);

        assert(to("mixed.example").value.peerAddress.value == four.withPort(443));
        assert(asked == 2);
        foreach (host; ["inside.example", "10.0.0.1", "half.example"])
        {
            const failure = to(host).error;
            assert(failure.error.kind == ErrorKind.addressRefused, host);
            assert(failure.report.phase == RacePhase.filter && failure.report.tried == 0);
            assert(failure.report.filtered == (host == "inside.example" ? 2 : 1));
        }
        foreach (ref const a; w.net.attempts)
            assert(a.to != inside.withPort(443), "a refused address was connected to");
    });
}

@("connector.simulated.readyDecides")
@system unittest
{
    /// What a handshake may say.
    static struct Refusal
    {
        int code;
    }

    /// Waits for one byte of the peer, as a handshake does.
    static struct Greeting
    {
        Net.Stream stream;
        ubyte first;
    }

    static Expected!(Greeting, Refusal, NoGcHook) greet(Net.Stream stream)
    {
        ubyte[1] byte_;
        auto got = stream.recvInto(byte_[]);
        if (got.hasError || got.value == 0)
            return err!(Greeting, NoGcHook)(Refusal(got.hasError ? 1 : 2));
        return ok!(Refusal, NoGcHook)(Greeting(move(stream), byte_[0]));
    }

    World world;
    world.run((ref w) {
        w.names.answer("h.example", AddressFamily.ipv6, [six]);
        w.names.answer("h.example", AddressFamily.ipv4, [four]);
        auto listener = move(w.net.listen(four.withPort(443)).value);
        cast(void) withScope!((ref sc) {
            sc.spawn(() {
                auto s = move(listener.accept().value);
                ubyte[1] hello = 7;
                const(ubyte)[][1] parts = [hello[]];
                assert(!s.sendAll(parts[]).hasError);
                cast(void) s.recvInto(hello[]);
            });
            // The first one accepts after 40 ms and says nothing for ever, so
            // the next begins 250 ms after that.
            w.answers(six, SimBehaviour.Kind.silent, 40);
            auto made = connectHost(w.sched, w.net, w.names, w.clock, "h.example", 443, &greet,
                AnyAddress.init);
            assert(made.value.first == 7 && w.now == 290 && w.starts == [0, 290]);
            assert(made.value.stream.peerAddress.value == four.withPort(443));
        })(w.sched);
        listener.close();

        // Its error is the failure's, with its own type.
        w.names.answer("closing.example", AddressFamily.ipv6, null);
        w.names.answer("closing.example", AddressFamily.ipv4, [otherFour]);
        w.answers(otherFour, SimBehaviour.Kind.closes);
        auto lost = connectHost(w.sched, w.net, w.names, w.clock, "closing.example", 443, &greet,
            AnyAddress.init);
        assert(lost.error.fromReady && lost.error.readyError.code == 2);
        assert(lost.error.report.phase == RacePhase.connect && lost.error.report.tried == 1);
        assert(lost.error.report.refused == 0);

        // So it is when an address before refused the connection.
        w.names.answer("half.example", AddressFamily.ipv6, [six]);
        w.names.answer("half.example", AddressFamily.ipv4, [otherFour]);
        w.answers(six, SimBehaviour.Kind.refuse);
        auto half = connectHost(w.sched, w.net, w.names, w.clock, "half.example", 443, &greet,
            AnyAddress.init);
        assert(half.error.fromReady && half.error.readyError.code == 2);
        assert(half.error.report.tried == 2 && half.error.report.refused == 1);
    });
}

@("connector.simulated.errorsOfLookups")
@system unittest
{
    World world;
    world.run((ref w) {
        ErrorKind of(string host)
        {
            const failure = connectHost(w.sched, w.net, w.names, w.clock, host, 443).error;
            assert(failure.report.phase == RacePhase.lookup && failure.report.tried == 0);
            return failure.error.kind;
        }

        // `unavailable` before `notFound`, in either order.
        w.names.fail("a.example", AddressFamily.ipv6, ErrorKind.notFound);
        w.names.fail("a.example", AddressFamily.ipv4, ErrorKind.unavailable, 5.msecs);
        w.names.fail("b.example", AddressFamily.ipv6, ErrorKind.unavailable);
        w.names.fail("b.example", AddressFamily.ipv4, ErrorKind.notFound, 5.msecs);
        w.names.fail("c.example", AddressFamily.ipv6, ErrorKind.unavailable);
        w.names.answer("c.example", AddressFamily.ipv4, null);
        assert(of("a.example") == ErrorKind.unavailable);
        assert(of("b.example") == ErrorKind.unavailable);
        assert(of("c.example") == ErrorKind.unavailable);
        assert(of("unknown.example") == ErrorKind.notFound);
        const asked = w.names.lookups;
        assert(of("127.1") == ErrorKind.invalidArgument);
        assert(w.names.lookups == asked);

        // An attempt's error is worth more than a lookup's.
        w.names.fail("d.example", AddressFamily.ipv6, ErrorKind.unavailable);
        w.names.answer("d.example", AddressFamily.ipv4, [four]);
        w.answers(four, SimBehaviour.Kind.refuse, 5);
        const failure = connectHost(w.sched, w.net, w.names, w.clock, "d.example", 443).error;
        assert(failure.error.kind == ErrorKind.connectionRefused);
        assert(failure.report.phase == RacePhase.connect && failure.report.refused == 1);
    });
}

@("connector.simulated.interruptedReturnsAtOnce")
@system unittest
{
    World world;
    world.run((ref w) {
        w.names.answer("silent.example", AddressFamily.ipv6, [six]);
        w.names.answer("silent.example", AddressFamily.ipv4, [four], Names.never);
        w.names.answer("lost.example", AddressFamily.ipv6, null, Names.never);
        w.names.answer("lost.example", AddressFamily.ipv4, null, Names.never);
        w.answers(six, SimBehaviour.Kind.never);
        foreach (host, phase; ["silent.example": RacePhase.connect, "lost.example": RacePhase.lookup])
        {
            const start = w.now;
            auto outcome = withDeadline!((ref sc) {
                const failure = connectHost(w.sched, w.net, w.names, w.clock, host, 443).error;
                assert(failure.error.kind == ErrorKind.cancelled, host);
                assert(failure.report.phase == phase, host);
                assert(w.names.running == 0 && w.net.parkedFibers == 0);
            })(w.sched, 100.msecs);
            assert(outcome.hasError && outcome.error.isTimeout && w.now - start == 100);
        }
        // The deadline of the race is another matter; it leaves no interrupt.
        ConnectOptions soon;
        soon.race.deadline = 1.seconds;
        const start = w.now;
        const failure = connectHost(w.sched, w.net, w.names, w.clock, "silent.example", 443,
            soon).error;
        assert(failure.report.phase == RacePhase.deadline && w.now - start == 1000);
        assert(failure.error.kind == ErrorKind.timedOut && failure.report.timedOut == 1);
        assert(!interruptRequested(*w.sched.currentContext()));
    });
}

@("connector.simulated.readyInTheTurnOfTheDeadlineWins")
@system unittest
{
    World world;
    world.run((ref w) {
        w.names.answer("h.example", AddressFamily.ipv6, [six]);
        w.names.answer("h.example", AddressFamily.ipv4, null);
        w.answers(six, SimBehaviour.Kind.silent, 1000);
        ConnectOptions options;
        options.race.deadline = 1.seconds;
        assert(connectHost(w.sched, w.net, w.names, w.clock, "h.example", 443, options).hasValue);
        assert(w.now == 1000);
    });
}

@("connector.simulated.defectOfReadyIsTheCallers")
@system unittest
{
    static IoResult!(Net.Stream) breaks(Net.Stream stream)
    {
        throw new Exception("a defect");
    }

    World world;
    world.run((ref w) {
        w.names.answer("h.example", AddressFamily.ipv6, [six, otherSix]);
        w.names.answer("h.example", AddressFamily.ipv4, [four], Names.never);
        w.answers(six, SimBehaviour.Kind.silent, 10);
        string seen;
        try
            cast(void) connectHost(w.sched, w.net, w.names, w.clock, "h.example", 443, &breaks,
                AnyAddress.init);
        catch (Exception e)
            seen = e.msg;
        assert(seen == "a defect");
        assert(w.names.running == 0 && w.net.openHandles == 0);
    });
}
