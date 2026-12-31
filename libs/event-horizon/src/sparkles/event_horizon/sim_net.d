/**
The simulated network (networking.md §9): a deterministic, in-memory handler of
the `net` capability. A test chooses capacities, segment sizes, latency and how
an address behaves, and reads back what was attempted and what was left open.

All waiting is in the executor's virtual time and ends when the waiting fiber's
scope is cancelled. There is no real I/O anywhere. (A test double: GC-backed
storage is fine here.)

$(B Effects-side module): fibers park through the loop-free `isTimedWaker` seam.
*/
module sparkles.event_horizon.sim_net;

import core.lifetime : move;
import core.stdc.errno : EADDRINUSE, EADDRNOTAVAIL, EBADF, ECANCELED, ECONNREFUSED, ECONNRESET,
    EHOSTUNREACH, ENOENT, EOPNOTSUPP, EPIPE;
import core.time : Duration, MonoTime;

import sparkles.event_horizon.capability : isTimedWaker, ParkResult;
import sparkles.event_horizon.errors : IoErrorStage, IoResult, OpKind, ioErr, ioOk;
import sparkles.event_horizon.net;

/// The properties of each direction of a simulated connection (EHN38).
struct SimLink
{
    /// Bytes that may be sent and not yet received; a send beyond them parks.
    size_t capacity = 64 * 1024;

    /// The most bytes one receive returns, and the unit in which sends travel.
    size_t segmentSize = size_t.max;

    /// The time from a send until the bytes, the end or the reset can be seen.
    Duration latency;

    /// Whether a reset destroys bytes that arrived before it and were not yet
    /// received. Systems differ, so a protocol must work with both (EHN40).
    bool resetDiscards;
}

/// How an address answers a connection attempt (EHN39).
struct SimBehaviour
{
    /// The kinds of answer.
    enum Kind : ubyte
    {
        listener,    /// whatever listens there; refused when nothing does
        refuse,      /// refuses
        never,       /// never answers
        unreachable, /// fails at once: there is no route
        silent,      /// accepts, then never sends and never reads
        closes,      /// accepts, then ends its direction in order at once
    }

    Kind kind;      /// the answer
    Duration delay; /// from the attempt to the answer
}

/// One connection attempt, as the network saw it (EHN41).
struct SimAttempt
{
    /// How it ended.
    enum Outcome : ubyte
    {
        pending,     /// not yet
        connected,   /// a stream was returned
        refused,     /// the address refused
        unreachable, /// there was no route
        cancelled,   /// the caller gave up
    }

    SockAddr to;        /// the address
    MonoTime startedAt; /// when `connect` was called
    MonoTime endedAt;   /// when it returned
    Outcome outcome;    /// how
}

/**
A deterministic in-memory network. A value of this type is a handle: copies
share one network, so it can be moved into a capability row at any time.
*/
struct SimNet(W)
if (isTimedWaker!W)
{
    enum string capName = "net";

    /// Constructs over the executor's park/wake view.
    this(W waker) @safe nothrow
    {
        _net = new Network;
        _net.waker = waker;
    }

    // ── the capability ──────────────────────────────────────────────────────

    /// A connected stream endpoint. Move-only; dropping it closes it.
    struct Stream
    {
        @disable this(this);

        ~this() @safe nothrow
        {
            close();
        }

        /// Parks until at least one byte is there. Zero is the peer's end.
        IoResult!uint recvInto(scope ubyte[] memory) @safe nothrow
        in (_net !is null, "receive on a closed stream")
        {
            const n = _net.receive(_conn, _side, memory);
            return n;
        }

        /// Sends the segments in order as if they were one; parks while the
        /// link is full.
        SendResult sendAll(scope const(ubyte)[][] segments...) @safe nothrow
        in (_net !is null, "send on a closed stream")
        in (segments.length <= maxSendSegments)
            => _net.send(_conn, _side, segments);

        /// Ends the sending direction after everything sent.
        IoResult!void shutdownSend() @safe nothrow
        in (_net !is null, "shutdown of a closed stream")
            => _net.endSending(_conn, _side);

        /// This end's address.
        IoResult!SockAddr localAddress() const @safe nothrow
            => _net is null ? ioErr!SockAddr(EBADF, OpKind.none)
                : ioOk(_conn.ends[_side].address);

        /// The peer's address.
        IoResult!SockAddr peerAddress() const @safe nothrow
            => _net is null ? ioErr!SockAddr(EBADF, OpKind.none)
                : ioOk(_conn.ends[1 - _side].address);

        /// Closes this end; idempotent. The peer sees an orderly end, or a
        /// reset when bytes it sent were never received.
        void close() @safe nothrow
        {
            if (_net is null)
                return;
            assert(!_conn.ends[_side].reading && !_conn.ends[_side].writing,
                "a stream closed while another fiber uses it");
            _net.closeEnd(_conn, _side);
            forget();
        }

        /// Closes this end so that the peer sees a reset.
        void reset() @safe nothrow
        {
            if (_net is null)
                return;
            _net.sendReset(_conn, _side);
            --_net.openHandles;
            forget();
        }

        /// Counts a slice lent by a `Receiver`.
        void noteLoan(int change) @safe nothrow @nogc
        {
            _net.lentSlices += change;
        }

    private:
        this(Network* net, Connection* conn, ubyte side) @safe nothrow @nogc
        {
            _net = net;
            _conn = conn;
            _side = side;
            ++net.openHandles;
        }

        void forget() @safe nothrow @nogc
        {
            _net = null;
            _conn = null;
        }

        Network* _net;
        Connection* _conn;
        ubyte _side; // 0: the end that connected, 1: the end that accepted
    }

    /// A listening endpoint. Move-only; dropping it closes it.
    struct Listener
    {
        @disable this(this);

        ~this() @safe nothrow
        {
            close();
        }

        /// Parks until a connection arrives.
        IoResult!Stream accept() @safe nothrow
        in (_net !is null, "accept on a closed listener")
            => _net.accept(_port);

        /// The bound address, with the port the network chose.
        IoResult!SockAddr localAddress() const @safe nothrow
            => _net is null ? ioErr!SockAddr(EBADF, OpKind.none) : ioOk(_port.at);

        /// Stops listening; idempotent. Connections that were not accepted are
        /// reset.
        void close() @safe nothrow
        {
            if (_net is null)
                return;
            assert(!_port.accepting, "a listener closed while another fiber uses it");
            _net.closePort(_port);
            _net = null;
            _port = null;
        }

    private:
        this(Network* net, Port* port) @safe nothrow @nogc
        {
            _net = net;
            _port = port;
            ++net.openHandles;
        }

        Network* _net;
        Port* _port;
    }

    /// Connects to `to`, which answers as scripted; parks until it does.
    IoResult!Stream connect(SockAddr to, StreamOptions options = StreamOptions.init) @safe nothrow
        => _net.connect(to);

    /// Listens at `at`. Port 0 chooses a free one.
    IoResult!Listener listen(SockAddr at, ListenOptions options = ListenOptions.init)
        @safe nothrow
        => _net.listen(at, options);

    // ── what a test sets and reads ──────────────────────────────────────────

    /// The link of every connection made from now on.
    void link(SimLink link) @safe nothrow @nogc
    in (link.capacity > 0 && link.segmentSize > 0)
    {
        _net.link = link;
    }

    /// Decides how `at` answers attempts that start from now on.
    void script(SockAddr at, SimBehaviour behaviour) @safe nothrow
    {
        foreach (ref s; _net.scripts)
            if (s.at == at)
            {
                s.behaviour = behaviour;
                return;
            }
        _net.scripts ~= Script(at, behaviour);
    }

    /// Every connection attempt so far, in order.
    const(SimAttempt)[] attempts() const @safe nothrow @nogc => _net.attempts;

    /// Streams and listeners that are open.
    uint openHandles() const @safe nothrow @nogc => _net.openHandles;

    /// Slices that receivers have lent and not taken back.
    uint lentSlices() const @safe nothrow @nogc => _net.lentSlices;

    /// Fibers that wait for this network.
    uint parkedFibers() const @safe nothrow @nogc => _net.parked;

private:
    static struct Script
    {
        SockAddr at;
        SimBehaviour behaviour;
    }

    /// Bytes under way or arrived, never more than one segment.
    static struct Segment
    {
        const(ubyte)[] bytes;
        MonoTime at; // when they can be received
    }

    /// One end of a connection, with what travels towards it.
    static struct End
    {
        SockAddr address;
        Segment[] incoming;
        size_t unread;              // bytes in `incoming`
        MonoTime endAt = never;     // the peer's orderly end arrives
        MonoTime resetAt = never;   // the peer's reset arrives
        bool sendingEnded;          // this end has ended its direction
        bool gone;                  // this end is closed
        bool deaf;                  // scripted: never reads
        W.Handle reader, writer;    // valid while `reading`, `writing`
        bool reading, writing;
    }

    enum MonoTime never = MonoTime.max;

    static struct Connection
    {
        End[2] ends;
        SimLink link;
    }

    static struct Pending
    {
        Connection* conn;
        MonoTime at;
    }

    static struct Port
    {
        SockAddr at;
        bool open = true;
        bool shared_;
        Pending[] backlog;
        W.Handle acceptor;
        bool accepting;
    }

    static struct Network
    {
    @safe nothrow:

        W waker;
        SimLink link;
        Script[] scripts;
        Port*[] ports;
        SimAttempt[] attempts;
        uint openHandles, lentSlices, parked;
        ushort nextPort = 49_152;

        /// This network, which lives on the garbage-collected heap.
        Network* self() @trusted @nogc => cast(Network*) cast(size_t) &this;

        /// Whether the calling fiber's scope is cancelled. Every operation asks
        /// first, as the loop does: a cancelled scope starts no new work.
        bool cancelled() => waker.interrupted(waker.prepare());

        /// Waits for a wake or for `until`; `false` when interrupted. The
        /// handle is withdrawn from the clock; the caller withdraws it from
        /// wherever it stored it.
        bool wait(W.Handle h, MonoTime until = never)
        {
            if (until != never)
                waker.wakeAt(h, until);
            ++parked;
            const r = waker.park(h);
            --parked;
            if (until != never)
                waker.withdraw(h);
            return r == ParkResult.woken;
        }

        void wakeReader(ref End end)
        {
            if (end.reading)
                waker.wake(end.reader);
        }

        void wakeWriter(ref End end)
        {
            if (end.writing)
                waker.wake(end.writer);
        }

        // ── connecting ──────────────────────────────────────────────────

        IoResult!Stream connect(SockAddr to)
        {
            const index = attempts.length;
            attempts ~= SimAttempt(to, waker.now, waker.now);

            IoResult!Stream fail(int code, SimAttempt.Outcome outcome, string context)
            {
                attempts[index].endedAt = waker.now;
                attempts[index].outcome = outcome;
                return ioErr!Stream(code, OpKind.connect, IoErrorStage.completion, context);
            }

            SimBehaviour behaviour;
            foreach (ref s; scripts)
                if (s.at == to)
                    behaviour = s.behaviour;

            if (cancelled())
                return fail(ECANCELED, SimAttempt.Outcome.cancelled, "connect interrupted");
            if (behaviour.kind == SimBehaviour.Kind.unreachable)
                return fail(EHOSTUNREACH, SimAttempt.Outcome.unreachable, "no route");

            const answerAt = behaviour.kind == SimBehaviour.Kind.never
                ? never : waker.now + behaviour.delay;
            while (waker.now < answerAt)
                if (!wait(waker.prepare(), answerAt))
                    return fail(ECANCELED, SimAttempt.Outcome.cancelled, "connect interrupted");

            auto conn = new Connection;
            conn.link = link;
            conn.ends[0].address = ephemeral(to);
            conn.ends[1].address = to;

            final switch (behaviour.kind)
            {
                case SimBehaviour.Kind.listener:
                    auto port = portAt(to);
                    if (port is null && to.family == AddressFamily.unix)
                        return fail(ENOENT, SimAttempt.Outcome.refused, "no socket at that path");
                    if (port is null)
                        return fail(ECONNREFUSED, SimAttempt.Outcome.refused,
                            "no listener at that address");
                    port.backlog ~= Pending(conn, waker.now);
                    if (port.accepting)
                        waker.wake(port.acceptor);
                    break;
                case SimBehaviour.Kind.refuse:
                    return fail(ECONNREFUSED, SimAttempt.Outcome.refused, "refused by the script");
                case SimBehaviour.Kind.silent:
                    conn.ends[1].deaf = true;
                    break;
                case SimBehaviour.Kind.closes:
                    conn.ends[1].deaf = true;
                    cast(void) endSending(conn, 1);
                    break;
                case SimBehaviour.Kind.never, SimBehaviour.Kind.unreachable:
                    assert(0, "answered above");
            }
            attempts[index].endedAt = waker.now;
            attempts[index].outcome = SimAttempt.Outcome.connected;
            return ioOk(Stream(self, conn, 0));
        }

        /// The address of a Unix-domain socket that is bound to nothing.
        static SockAddr unnamed()
        {
            auto a = unixSocket("-").value;
            a.len = 2; // the family alone
            return a;
        }

        SockAddr ephemeral(SockAddr to)
        {
            if (to.family == AddressFamily.unix)
                return unnamed;
            const port = nextPort++;
            return to.family == AddressFamily.ipv6 ? ipv6("::1", port) : ipv4("127.0.0.1", port);
        }

        // ── listening ───────────────────────────────────────────────────

        IoResult!Listener listen(SockAddr at, in ListenOptions options)
        {
            const isUnix = at.family == AddressFamily.unix && at.unixPath.length > 0;
            if (!at.isIp && !isUnix)
                return ioErr!Listener(EADDRNOTAVAIL, OpKind.none, IoErrorStage.setup,
                    "neither an IP address nor a path");
            if (isUnix && options.sharePort)
                return ioErr!Listener(EOPNOTSUPP, OpKind.none, IoErrorStage.setup,
                    "a path belongs to one socket");
            if (at.isIp && at.port == 0)
                at = at.withPort(nextPort++);
            foreach (p; ports)
                if (p.open && p.at == at && !(p.shared_ && options.sharePort))
                    return ioErr!Listener(EADDRINUSE, OpKind.none, IoErrorStage.setup,
                        "another listener has the port");
            auto port = new Port(at);
            port.shared_ = options.sharePort;
            ports ~= port;
            return ioOk(Listener(self, port));
        }

        /// The open port at `at`; of several that share it, the one with the
        /// fewest waiting connections.
        Port* portAt(in SockAddr at)
        {
            Port* best;
            foreach (p; ports)
                if (p.open && p.at == at
                    && (best is null || p.backlog.length < best.backlog.length))
                    best = p;
            return best;
        }

        IoResult!Stream accept(Port* port)
        in (!port.accepting, "two fibers accept from one listener")
        {
            if (cancelled())
                return ioErr!Stream(ECANCELED, OpKind.accept, IoErrorStage.submit,
                    "accept interrupted");
            while (port.backlog.length == 0)
            {
                port.acceptor = waker.prepare();
                port.accepting = true;
                const woken = wait(port.acceptor);
                port.accepting = false;
                if (!woken)
                    return ioErr!Stream(ECANCELED, OpKind.accept, IoErrorStage.completion,
                        "accept interrupted");
            }
            auto conn = port.backlog[0].conn;
            port.backlog = port.backlog[1 .. $];
            return ioOk(Stream(self, conn, 1));
        }

        void closePort(Port* port)
        {
            port.open = false;
            foreach (ref p; port.backlog)
                sendReset(p.conn, 1);
            port.backlog = null;
            --openHandles;
        }

        // ── bytes ───────────────────────────────────────────────────────

        IoResult!uint receive(Connection* conn, ubyte side, scope ubyte[] memory)
        {
            auto end = &conn.ends[side];
            assert(!end.reading, "two fibers receive from one stream");
            if (cancelled())
                return ioErr!uint(ECANCELED, OpKind.recv, IoErrorStage.submit,
                    "receive interrupted");
            for (;;)
            {
                const now = waker.now;
                const arrived = end.incoming.length > 0 && end.incoming[0].at <= now;
                if (end.resetAt <= now && (!arrived || conn.link.resetDiscards))
                    return ioErr!uint(ECONNRESET, OpKind.recv, IoErrorStage.completion,
                        "reset by the peer");
                if (arrived)
                {
                    auto s = &end.incoming[0];
                    const n = s.bytes.length < memory.length ? s.bytes.length : memory.length;
                    memory[0 .. n] = s.bytes[0 .. n];
                    s.bytes = s.bytes[n .. $];
                    if (s.bytes.length == 0)
                        end.incoming = end.incoming[1 .. $];
                    end.unread -= n;
                    wakeWriter(conn.ends[1 - side]);
                    return ioOk(cast(uint) n);
                }
                if (end.incoming.length == 0 && end.endAt <= now)
                    return ioOk(0u);

                auto until = end.incoming.length > 0 ? end.incoming[0].at : end.endAt;
                if (end.resetAt < until)
                    until = end.resetAt;
                end.reader = waker.prepare();
                end.reading = true;
                const woken = wait(end.reader, until);
                end.reading = false;
                if (!woken)
                    return ioErr!uint(ECANCELED, OpKind.recv, IoErrorStage.completion,
                        "receive interrupted");
            }
        }

        SendResult send(Connection* conn, ubyte side, scope const(ubyte)[][] segments)
        {
            auto from = &conn.ends[side];
            auto to = &conn.ends[1 - side];
            assert(!from.writing, "two fibers send on one stream");

            size_t accepted;
            SendResult fail(int code, string context)
                => SendResult(accepted, ioErr!void(code, OpKind.send,
                    IoErrorStage.completion, context));

            size_t total;
            foreach (s; segments)
                total += s.length;

            if (total > 0 && cancelled())
                return fail(ECANCELED, "send interrupted");

            size_t slice, offset; // the next byte to take
            while (accepted < total)
            {
                if (from.sendingEnded)
                    return fail(EPIPE, "the sending direction has ended");
                if (from.resetAt <= waker.now)
                    return fail(ECONNRESET, "reset by the peer");
                // What fits still leaves; the answer to it is a reset.
                if (to.gone)
                    arrive(*from, waker.now + 2 * conn.link.latency);

                const room = conn.link.capacity - to.unread;
                if (room == 0)
                {
                    from.writer = waker.prepare();
                    from.writing = true;
                    const woken = wait(from.writer, from.resetAt);
                    from.writing = false;
                    if (!woken)
                        return fail(ECANCELED, "send interrupted");
                    continue;
                }

                size_t length = total - accepted;
                if (length > room)
                    length = room;
                if (length > conn.link.segmentSize)
                    length = conn.link.segmentSize;
                auto bytes = new ubyte[length];
                for (size_t filled; filled < length;)
                {
                    const rest = segments[slice][offset .. $];
                    const n = rest.length < length - filled ? rest.length : length - filled;
                    bytes[filled .. filled + n] = rest[0 .. n];
                    filled += n;
                    offset += n;
                    if (offset == segments[slice].length)
                    {
                        ++slice;
                        offset = 0;
                    }
                }
                accepted += length;
                to.unread += length;
                to.incoming ~= Segment(bytes, waker.now + conn.link.latency);
                wakeReader(*to);
            }
            return SendResult(accepted);
        }

        IoResult!void endSending(Connection* conn, ubyte side)
        {
            auto from = &conn.ends[side];
            if (from.resetAt <= waker.now)
                return ioErr!void(ECONNRESET, OpKind.shutdown, IoErrorStage.completion,
                    "reset by the peer");
            if (from.sendingEnded)
                return ioOk();
            from.sendingEnded = true;
            auto to = &conn.ends[1 - side];
            to.endAt = waker.now + conn.link.latency;
            wakeReader(*to);
            return ioOk();
        }

        /// A reset arrives at `end` at `at`.
        void arrive(ref End end, MonoTime at)
        {
            if (at < end.resetAt)
                end.resetAt = at;
            wakeReader(end);
            wakeWriter(end);
        }

        void sendReset(Connection* conn, ubyte side)
        {
            conn.ends[side].gone = true;
            arrive(conn.ends[1 - side], waker.now + conn.link.latency);
        }

        void closeEnd(Connection* conn, ubyte side)
        {
            auto end = &conn.ends[side];
            --openHandles;
            if (end.unread > 0)
                return sendReset(conn, side);
            end.gone = true;
            cast(void) endSending(conn, side);
            // A peer that waits for room will never get it.
            if (conn.ends[1 - side].writing)
                arrive(conn.ends[1 - side], waker.now + conn.link.latency);
        }
    }

    Network* _net;
}
