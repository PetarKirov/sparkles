/**
The connection racer (networking.md §6): decides which address of a host is
tried when, and which attempt wins, following
$(LINK2 https://www.rfc-editor.org/rfc/rfc8305, RFC 8305).

It is a value that performs no I/O, reads no clock and allocates nothing. A
driver tells it what happened and when, then takes its actions until one of them
says to wait or that the race has ended:

---
racer.answered(now, AddressFamily.ipv6, addresses);
for (;;)
{
    const action = racer.next(now);
    // start, cancel, wait, succeed or fail
}
---

Tell it everything that happened in one turn before asking: of two attempts that
are ready together the older one wins, and one that is ready together with the
deadline beats it (EHN28).

$(B Effects-side module): imports no ring, loop or scheduler.
*/
module sparkles.event_horizon.connect_racer;

import core.time : Duration, MonoTime, msecs, seconds;

import sparkles.event_horizon.address : AddressFamily, SockAddr;
import sparkles.event_horizon.errors : ErrorKind;

/// The delays and bounds of a race. The defaults are those of the
/// specification (EHN-D4).
struct RaceConfig
{
    /// How long an address of the other family waits for the preferred one.
    Duration resolutionDelay = 25.msecs;

    /// The time from one start to the next while nothing fails.
    Duration attemptDelay = 250.msecs;

    /// The time for lookups and all attempts together (EHN31).
    Duration deadline = 10.seconds;
}

/// Attempts that run at the same time.
enum uint maxRunningAttempts = 6;

/// Addresses of one family that take part.
enum uint maxFamilyAddresses = 16;

/// What the driver does next.
struct RaceAction
{
    /// The kinds of action.
    enum Kind : ubyte
    {
        start,   /// connect to `address` as attempt `attempt`
        wait,    /// nothing until `until`, or until something happens
        cancel,  /// end `attempt` and close what it holds
        succeed, /// `attempt` has won; every other one is cancelled already
        fail,    /// the race is lost; `RaceReport` says why
    }

    Kind kind;        /// which one
    uint attempt;     /// number of the attempt, counted from 0 by start
    SockAddr address; /// for `start`
    MonoTime until;   /// for `wait`; never later than the deadline
}

/// The part of the work in which a race failed (EHN31).
enum RacePhase : ubyte
{
    lookup,   /// the name gave no address
    filter,   /// the filter refused every address
    connect,  /// every attempt failed
    deadline, /// the time was up
}

/// What happened in a race.
struct RaceReport
{
    RacePhase phase; /// where it failed; meaningful after `fail`
    uint tried;      /// addresses an attempt was started for
    uint refused;    /// of these, refused by the peer
    uint timedOut;   /// of these, without an answer in time
    uint filtered;   /// addresses the filter refused; none of them was tried
}

/// The state machine. See the module's documentation.
struct ConnectRacer
{
@safe pure nothrow @nogc:

    /// Starts a race at `now`.
    this(MonoTime now, RaceConfig config = RaceConfig.init)
    {
        _config = config;
        _deadline = now + config.deadline;
    }

    // ── what happened ───────────────────────────────────────────────────────

    /// The lookup of `family` has ended: with `addresses`, which the filter
    /// allowed, and `filtered` others, which it refused. Both may be none.
    /// Addresses beyond `maxFamilyAddresses` are left out.
    void answered(MonoTime now, AddressFamily family, scope const SockAddr[] addresses,
        uint filtered = 0)
    in (family == AddressFamily.ipv6 || family == AddressFamily.ipv4)
    {
        auto f = &_families[indexOf(family)];
        assert(!f.finished, "a family answers once");
        f.finished = true;
        _report.filtered += filtered;
        if (addresses.length == 0)
            return;
        foreach (a; addresses[0 .. $ < maxFamilyAddresses ? $ : maxFamilyAddresses])
            f.addresses[f.count++] = a;
        f.answeredAt = now;
    }

    /// Attempt `attempt` has its transport connection and still has work to do
    /// before it is ready.
    void connected(MonoTime now, uint attempt)
    in (runs(attempt))
    {
        auto a = &_attempts[attempt];
        if (a.connected)
            return;
        a.connected = true;
        if (attempt + 1 == _started)
            _nextStart = now + _config.attemptDelay;
    }

    /// Attempt `attempt` has the caller's connection.
    void ready(uint attempt)
    in (runs(attempt))
    {
        _attempts[attempt].state = State.ready;
    }

    /// Attempt `attempt` has failed.
    void failed(uint attempt, ErrorKind kind)
    in (runs(attempt))
    {
        _attempts[attempt].state = State.ended;
        --_running;
        if (kind == ErrorKind.connectionRefused)
            ++_report.refused;
        else if (kind == ErrorKind.timedOut)
            ++_report.timedOut;
    }

    // ── what to do ──────────────────────────────────────────────────────────

    /// The next action at `now`. Carry it out and ask again, until it is `wait`,
    /// `succeed` or `fail`.
    RaceAction next(MonoTime now)
    {
        if (_winner == none)
            foreach (i; 0 .. _started)
                if (_attempts[i].state == State.ready)
                {
                    _winner = i;
                    break;
                }

        const expired = _winner == none && (_expired || now >= _deadline);
        if (_winner != none || expired)
        {
            _expired = expired;
            foreach (i; 0 .. _started)
                if (i != _winner && (_attempts[i].state == State.running
                    || _attempts[i].state == State.ready))
                {
                    _attempts[i].state = State.ended;
                    --_running;
                    if (expired)
                        ++_report.timedOut;
                    return RaceAction(RaceAction.Kind.cancel, i);
                }
            if (_winner != none)
                return RaceAction(RaceAction.Kind.succeed, _winner);
            return fail(RacePhase.deadline);
        }

        MonoTime at;
        if (mayStart(at))
        {
            if (now >= at)
                return start(now);
            return RaceAction(RaceAction.Kind.wait, 0, SockAddr.init,
                at < _deadline ? at : _deadline);
        }
        if (_running == 0 && _families[0].finished && _families[1].finished)
            return fail(_report.tried > 0 ? RacePhase.connect
                    : _report.filtered > 0 ? RacePhase.filter : RacePhase.lookup);
        return RaceAction(RaceAction.Kind.wait, 0, SockAddr.init, _deadline);
    }

    /// What has happened so far.
    RaceReport report() const => _report;

    /// When the race fails if nothing wins.
    MonoTime deadline() const => _deadline;

private:
    enum uint none = uint.max;
    enum uint preferred = 0; // index of IPv6 (EHN25)

    enum State : ubyte
    {
        running,
        ready,
        ended,
    }

    static struct Attempt
    {
        State state;
        bool connected;
    }

    static struct Family
    {
        SockAddr[maxFamilyAddresses] addresses;
        uint count, tried;
        bool finished;
        MonoTime answeredAt;

        bool untried() const @safe pure nothrow @nogc => tried < count;
    }

    static uint indexOf(AddressFamily family) => family == AddressFamily.ipv6 ? 0 : 1;

    bool runs(uint attempt) const
        => attempt < _started && _attempts[attempt].state == State.running;

    /// Whether an attempt can start without anything else happening, and when.
    bool mayStart(out MonoTime at) const
    {
        if (_running == maxRunningAttempts || !(_families[0].untried || _families[1].untried))
            return false;
        if (_started > 0)
            // The newest one has failed, however long ago, or its time is over.
            at = _attempts[_started - 1].state == State.ended ? MonoTime.min : _nextStart;
        else if (_families[preferred].finished)
            at = MonoTime.min;
        else
            at = _families[1 - preferred].answeredAt + _config.resolutionDelay;
        return true;
    }

    RaceAction start(MonoTime now)
    {
        // The families take turns while both have addresses (EHN26).
        uint f = _started == 0 ? preferred : 1 - _lastFamily;
        if (!_families[f].untried)
            f = 1 - f;
        _lastFamily = f;
        auto family = &_families[f];
        const id = _started++;
        _attempts[id] = Attempt.init;
        ++_running;
        ++_report.tried;
        _nextStart = now + _config.attemptDelay;
        return RaceAction(RaceAction.Kind.start, id, family.addresses[family.tried++]);
    }

    RaceAction fail(RacePhase phase)
    {
        _report.phase = phase;
        return RaceAction(RaceAction.Kind.fail);
    }

    RaceConfig _config;
    MonoTime _deadline;
    MonoTime _nextStart; // the newest attempt's time is over
    Family[2] _families;
    Attempt[2 * maxFamilyAddresses] _attempts;
    RaceReport _report;
    uint _started, _running;
    uint _lastFamily;
    uint _winner = none;
    bool _expired;
}

// ── tests ───────────────────────────────────────────────────────────────────

version (unittest)
{
    /// How a scripted peer behaves, in milliseconds.
    private struct Peer
    {
        enum int never = int.max;

        int answer;             // from the start of the attempt
        ErrorKind failure;      // `other`: it accepts
        int handshake;          // from the connection until it is ready
    }

    /// A peer that accepts, and is ready `handshake` after that.
    private Peer accepts(int after, int handshake = 0) @safe pure nothrow @nogc
        => Peer(after, ErrorKind.other, handshake);

    /// A peer that fails.
    private Peer refuses(int after, ErrorKind kind = ErrorKind.connectionRefused)
        @safe pure nothrow @nogc => Peer(after, kind);

    private enum Peer silent = Peer(Peer.never);

    /// The answer of one lookup.
    private struct Answer
    {
        int at;
        Peer[] peers;
        uint filtered;
    }

    /// What a race did, in milliseconds since its beginning.
    private struct Course
    {
        int[] starts;       // of each attempt
        string families;    // of each attempt: '6' or '4'
        int end;            // when it ended
        int winner = -1;    // the attempt, or -1
        int[] cancelled;    // attempts, in order
        RaceReport report;
    }

    /// Plays a race against scripted answers and checks the rules that hold for
    /// every race on the way.
    private Course race(Answer v6, Answer v4, RaceConfig config = RaceConfig.init) @safe pure nothrow
    {
        enum MonoTime zero = MonoTime.zero;
        static struct Running
        {
            Peer peer;
            int start;
            bool connected, over;
        }

        auto racer = ConnectRacer(zero, config);
        Answer[2] answers = [v6, v4];
        bool[2] told;
        Running[] attempts;
        Course course;
        int now;

        for (;;)
        {
            // Everything that happens in this turn, before anything is asked.
            foreach (f, ref answer; answers)
                if (!told[f] && answer.at <= now)
                {
                    told[f] = true;
                    SockAddr[] list;
                    foreach (i; 0 .. answer.peers.length)
                        list ~= SockAddr.init.withFamily(f == 0, cast(ushort) i);
                    racer.answered(zero + now.msecs, f == 0 ? AddressFamily.ipv6
                        : AddressFamily.ipv4, list, answer.filtered);
                }
            foreach (i, ref a; attempts)
            {
                const id = cast(uint) i;
                if (a.over || a.peer.answer == Peer.never || a.start + a.peer.answer > now)
                    continue;
                if (a.peer.failure != ErrorKind.other)
                {
                    a.over = true;
                    racer.failed(id, a.peer.failure);
                    continue;
                }
                const readyAt = a.peer.handshake == Peer.never ? Peer.never
                    : a.start + a.peer.answer + a.peer.handshake;
                if (readyAt <= now)
                {
                    a.over = true;
                    racer.ready(id);
                }
                else if (!a.connected)
                {
                    a.connected = true;
                    racer.connected(zero + now.msecs, id);
                }
            }

            int until;
            bool asking = true;
            while (asking)
            {
                const action = racer.next(zero + now.msecs);
                final switch (action.kind)
                {
                    case RaceAction.Kind.start:
                        assert(action.attempt == attempts.length, "attempts are numbered in order");
                        const six = action.address.family == AddressFamily.ipv6;
                        attempts ~= Running(answers[six ? 0 : 1].peers[action.address.port], now);
                        course.starts ~= now;
                        course.families ~= six ? '6' : '4';
                        uint running;
                        foreach (ref a; attempts)
                            running += !a.over;
                        assert(running <= maxRunningAttempts);
                        // An answer without delay is told before the next question.
                        if (attempts[$ - 1].peer.answer == 0)
                        {
                            until = now;
                            asking = false;
                        }
                        break;
                    case RaceAction.Kind.cancel:
                        course.cancelled ~= action.attempt;
                        attempts[action.attempt].over = true;
                        break;
                    case RaceAction.Kind.wait:
                        until = cast(int)(action.until - zero).total!"msecs";
                        assert(until > now, "a wait that is over already");
                        asking = false;
                        break;
                    case RaceAction.Kind.succeed, RaceAction.Kind.fail:
                        course.end = now;
                        if (action.kind == RaceAction.Kind.succeed)
                            course.winner = action.attempt;
                        foreach (i, ref a; attempts)
                            assert(a.over, "an attempt still runs after the race");
                        course.report = racer.report;
                        return course;
                }
            }

            void consider(int at)
            {
                if (at > now && at < until)
                    until = at;
            }

            foreach (f, ref answer; answers)
                if (!told[f])
                    consider(answer.at);
            foreach (ref a; attempts)
                if (!a.over && a.peer.answer != Peer.never)
                {
                    consider(a.start + a.peer.answer);
                    if (a.peer.failure == ErrorKind.other && a.peer.handshake != Peer.never)
                        consider(a.start + a.peer.answer + a.peer.handshake);
                }
            now = until;
        }
    }

    /// An address whose port tells the script's entry apart.
    private SockAddr withFamily(SockAddr, bool six, ushort index) @safe pure nothrow @nogc
    {
        import sparkles.event_horizon.address : ipv4, ipv6;

        return six ? ipv6("2001:db8::1", index) : ipv4("192.0.2.1", index);
    }
}

@("connectRacer.researchTable")
@safe pure nothrow unittest
{
    static void check(Course c, int[] starts, string families, int end, int winner,
        int[] cancelled = null)
    {
        assert(c.starts == starts);
        assert(c.families == families);
        assert(c.end == end && c.winner == winner);
        assert(c.cancelled == cancelled);
    }

    const ok = [accepts(10)];
    auto good = Answer(0, ok.dup);
    // Both families answer at once and IPv6 accepts.
    check(race(good, good), [0], "6", 10, 0);
    // IPv6 is silent.
    check(race(Answer(0, [silent]), good), [0, 250], "64", 260, 1, [0]);
    // IPv6 refuses at 5 ms.
    check(race(Answer(0, [refuses(5)]), good), [0, 5], "64", 15, 1);
    // IPv6 is unreachable at once.
    check(race(Answer(0, [refuses(0, ErrorKind.unreachable)]), good), [0, 0], "64", 10, 1);
    // The preferred family answers within the resolution delay, and after it.
    check(race(Answer(20, ok.dup), good), [20], "6", 30, 0);
    check(race(Answer(40, ok.dup), good), [25], "4", 35, 0);
    // It answers that it has no address.
    check(race(Answer(5), good), [5], "4", 15, 0);
    // IPv6 accepts at 255 ms, IPv4 5 ms after its start: the older one wins.
    check(race(Answer(0, [accepts(255)]), Answer(0, [accepts(5)])), [0, 250], "64", 255, 0, [1]);
    // The filter refused every address.
    auto none = race(Answer(0, null, 2), Answer(0, null, 1));
    check(none, null, null, 0, -1);
    assert(none.report == RaceReport(phase: RacePhase.filter, filtered: 3));
    // Two addresses per family, all silent, one second.
    auto late = race(Answer(0, [silent, silent]), Answer(0, [silent, silent]),
        RaceConfig(deadline: 1.seconds));
    check(late, [0, 250, 500, 750], "6464", 1000, -1, [0, 1, 2, 3]);
    assert(late.report == RaceReport(phase: RacePhase.deadline, tried: 4, timedOut: 4));
}

@("connectRacer.specificationTable")
@safe pure nothrow unittest
{
    // IPv6 connects at 10 ms and never becomes ready: 250 ms count from there.
    auto c = race(Answer(0, [accepts(10, Peer.never)]), Answer(0, [accepts(10)]));
    assert(c.starts == [0, 260] && c.end == 270 && c.winner == 1 && c.cancelled == [0]);

    // The first connects at 300 ms, when it is not the newest any more.
    c = race(Answer(0, [accepts(300, Peer.never), silent]), Answer(0, [silent, silent]));
    assert(c.starts == [0, 250, 500, 750] && c.families == "6464" && c.end == 10_000);

    // A at 0, AAAA at 40 ms, and IPv4 refuses at 26 ms.
    c = race(Answer(40, [accepts(10)]), Answer(0, [refuses(1)]));
    assert(c.starts == [25, 40] && c.families == "46" && c.end == 50 && c.winner == 1);

    // Eight silent addresses: six run, and no more start.
    auto four = [silent, silent, silent, silent];
    c = race(Answer(0, four), Answer(0, four));
    assert(c.starts == [0, 250, 500, 750, 1000, 1250] && c.end == 10_000);
    assert(c.report == RaceReport(phase: RacePhase.deadline, tried: 6, timedOut: 6));

    // The second refuses at 1400 ms: a seventh starts 250 ms after the sixth.
    c = race(Answer(0, four), Answer(0, [refuses(1150), silent, silent, silent]));
    assert(c.starts == [0, 250, 500, 750, 1000, 1250, 1500] && c.end == 10_000);
    assert(c.report == RaceReport(phase: RacePhase.deadline, tried: 7, refused: 1, timedOut: 6));

    // Everything refuses at once.
    c = race(Answer(0, [refuses(0)]), Answer(0, [refuses(0)]));
    assert(c.starts == [0, 0] && c.end == 0 && c.winner == -1);
    assert(c.report == RaceReport(phase: RacePhase.connect, tried: 2, refused: 2));

    // Ready in the turn in which the deadline passes.
    c = race(Answer(0, [accepts(1000)]), Answer(0, [silent]), RaceConfig(deadline: 1.seconds));
    assert(c.end == 1000 && c.winner == 0 && c.cancelled == [1]);
    assert(c.report.timedOut == 0, "a loser did not time out");
}

@("connectRacer.lookups")
@safe pure nothrow unittest
{
    // Neither family has an address: known when the second one says so.
    auto c = race(Answer(3), Answer(8));
    assert(c.end == 8 && c.report == RaceReport(phase: RacePhase.lookup));

    // A lookup that never ends, and nothing to try.
    c = race(Answer(Peer.never), Answer(1), RaceConfig(deadline: 100.msecs));
    assert(c.end == 100 && c.report == RaceReport(phase: RacePhase.deadline));

    // An attempt that failed leaves the race open while a lookup runs.
    c = race(Answer(500, [accepts(10)]), Answer(0, [refuses(1)]));
    assert(c.starts == [25, 500] && c.end == 510 && c.winner == 1);

    // A late answer joins the race and cancels nothing (EHN27).
    c = race(Answer(100, [silent]), Answer(0, [accepts(400)]));
    assert(c.starts == [25, 275] && c.families == "46");
    assert(c.end == 425 && c.winner == 0 && c.cancelled == [1]);
}

@("connectRacer.moreAddressesThanTakePart")
@safe pure nothrow unittest
{
    Peer[] many;
    foreach (_; 0 .. 40)
        many ~= refuses(1);
    auto c = race(Answer(0, many), Answer(0, many));
    assert(c.report == RaceReport(phase: RacePhase.connect, tried: 32, refused: 32));
    assert(c.end == 32, "each failure starts the next at once");
}

/// Races of random scripts: `race` checks what must hold for each.
@("connectRacer.randomScripts")
@safe unittest
{
    import std.random : Random, uniform;

    auto random = Random(20_261_231);
    foreach (_; 0 .. 3000)
    {
        Answer answer()
        {
            Answer a;
            a.at = uniform(0, 4, random) == 0 ? Peer.never : uniform(0, 60, random);
            foreach (__; 0 .. uniform(0, 7, random))
                switch (uniform(0, 4, random))
                {
                    case 0: a.peers ~= silent; break;
                    case 1: a.peers ~= refuses(uniform(0, 700, random)); break;
                    case 2: a.peers ~= accepts(uniform(0, 700, random), Peer.never); break;
                    default: a.peers ~= accepts(uniform(0, 900, random), uniform(0, 300, random));
                }
            return a;
        }

        auto v6 = answer(), v4 = answer();
        const c = race(v6, v4, RaceConfig(deadline: 2.seconds));
        assert(c.end <= 2000);
        assert(c.report.tried == c.starts.length);
        foreach (i, start; c.starts)
            assert(i == 0 || start >= c.starts[i - 1]);
        if (c.winner < 0 && c.end < 2000)
            assert(c.report.phase != RacePhase.deadline);
        // The result does not depend on anything but the script.
        assert(race(v6, v4, RaceConfig(deadline: 2.seconds)) == c);
    }
}
