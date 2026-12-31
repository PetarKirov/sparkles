/**
 * Full async EventLoop!IocpBackend fiber echo on Windows (run under Wine):
 * accept (AcceptEx) and connect (ConnectEx) go through the loop too, so the
 * whole echo — accept, connect, recv, send — is driven by the fibers + IOCP.
 */
module sparkles.event_horizon.tests.echo_iocp_async;

import core.lifetime : move;
import std.stdio : writefln, writeln;

import sparkles.base.buffer : SharedBuffer;
import core.time : msecs;
import sparkles.event_horizon.io : Listener, Stream, recv, send, sleep;
import sparkles.event_horizon.net : ipv4;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.socket : RingNet;

static immutable payload = cast(immutable ubyte[]) "hello, iocp async";

void echo(ref Stream conn)
{
    SharedBuffer!(ubyte, 64) buf;
    buf.length = 64;
    auto r = conn.recv(move(buf));
    buf = move(r.buf);
    if (r.res.hasError || r.res.value == 0)
        return;
    buf.length = r.res.value;
    cast(void) conn.send(move(buf));
}

int main()
{
    Sched sched;
    if (Sched.create(sched).hasError)
    {
        writeln("SKIP: IOCP unavailable");
        return 1;
    }
    scope (exit) sched.destroy();

    // The same direct-style pipe verbs used by process supervision, with
    // native HANDLE ownership rather than truncated Winsock-style integers.
    {
        import sparkles.event_horizon.io : read, write;
        import sparkles.event_horizon.sys.pipe : NativePipe;

        NativePipe pipe;
        assert(!NativePipe.create(pipe).hasError);
        auto piped = sched.run(() {
            assert(!sched.spawn(() {
                SharedBuffer!(ubyte, 64) bytes;
                bytes ~= payload[];
                auto result = write(pipe.writer, move(bytes));
                assert(!result.res.hasError && result.res.value == payload.length);
                pipe.writer.close();
            }).hasError);
            SharedBuffer!(ubyte, 64) bytes;
            bytes.length = 64;
            auto got = read(pipe.reader, move(bytes));
            assert(!got.res.hasError && got.res.value == payload.length);
            assert(got.buf[][0 .. got.res.value] == payload[]);
            auto eof = read(pipe.reader, move(got.buf));
            assert(!eof.res.hasError && eof.res.value == 0);
        });
        assert(!piped.hasError);
    }

    auto net = RingNet(&sched);
    auto listener = move(net.listen(ipv4("127.0.0.1", 0)).value);
    const at = listener.localAddress.value;
    bool verified;
    auto r = sched.run(() {
        // Server fiber: accept a connection through the loop (AcceptEx).
        cast(void) sched.spawn(() {
            auto conn = listener.accept();
            if (conn.hasValue)
                echo(conn.value);
        });

        // Client fiber (root): connect through the loop (ConnectEx).
        // Exercise a timer through the loop (the IOCP OpTimeout path).
        cast(void) sleep(sched, 5.msecs);
        auto connected = net.connect(at);
        if (connected.hasError)
            return;
        auto client = move(connected.value);
        SharedBuffer!(ubyte, 64) msg;
        msg ~= payload[];
        auto sent = client.send(move(msg));
        assert(!sent.res.hasError);
        SharedBuffer!(ubyte, 64) back;
        back.length = 64;
        auto echoed = client.recv(move(back));
        if (!echoed.res.hasError)
            verified = echoed.buf[][0 .. echoed.res.value] == payload[];
    });
    assert(!r.hasError);

    // The synchronous owner-teardown barrier must consume both the target's
    // terminal packet and the internal cancellation acknowledgment.
    {
        import core.stdc.errno : ECANCELED;
        import core.time : seconds;
        import sparkles.event_horizon.op : Completion, OpAccept;

        struct Cancelled { uint calls; int res; }
        static void onCancelled(void* p, ref Completion c) nothrow @nogc
        {
            auto state = cast(Cancelled*) p;
            ++state.calls;
            state.res = c.res;
        }
        Cancelled timerState, acceptState;
        auto timer = sched.loop.submitAfter(60.seconds, &onCancelled, &timerState);
        assert(timer.hasValue);
        assert(!sched.loop.cancelAndWait(timer.value).hasError);
        assert(timerState.calls == 1 && timerState.res == -ECANCELED);
        auto pendingAccept = sched.loop.submit(OpAccept(listener.fd),
            &onCancelled, &acceptState);
        assert(pendingAccept.hasValue);
        assert(!sched.loop.cancelAndWait(pendingAccept.value).hasError);
        assert(acceptState.calls == 1 && acceptState.res == -ECANCELED);
        assert(!sched.loop.cancelAndWait(pendingAccept.value).hasError);
        assert(sched.loop.inFlight == 0);
    }

    // The external waker (SPEC §5.6): a foreign thread posts to the port
    // and the blocked wait returns well before its own deadline.
    bool wokeEarly;
    {
        import core.thread : Thread;
        import core.time : MonoTime, seconds;

        import sparkles.event_horizon.loop : RunStatus;

        auto w = sched.loop.waker();
        assert(w.hasValue, "waker() must arm on IOCP");
        auto waker = w.value;
        auto t = new Thread({
            Thread.sleep(20.msecs);
            waker.wake();
        });
        t.start();
        const before = MonoTime.currTime;
        auto st = sched.loop.runOnce(5.seconds);
        const elapsed = MonoTime.currTime - before;
        t.join();
        assert(st.hasValue && st.value == RunStatus.dispatched,
            "the cross-thread wake surfaced as a dispatched iteration");
        wokeEarly = elapsed < 2.seconds;
        assert(wokeEarly, "the wait ended on the wake, not the deadline");
    }

    if (verified && wokeEarly)
        writefln("ok: %d-byte payload echoed — native pipe I/O and accept+connect+recv+send through IOCP; cancel barriers and cross-thread waker verified",
            payload.length);
    else
        writeln("FAILED");
    return verified && wokeEarly ? 0 : 1;
}
