#!/usr/bin/env dub
/+ dub.sdl:
    name "event_horizon_fiber_echo"
    dependency "sparkles:event-horizon" path="../../.."
    platforms "linux" "osx"
    targetPath "build"
    // Platform default, or `-c libkqueue` for the Linux peer path.
    // `targetType "executable"` is required once any configuration is
    // declared (otherwise a single-file package silently builds a library).
    configuration "default-backend" {
        targetType "executable"
    }
    configuration "libkqueue" {
        targetType "executable"
        subConfiguration "sparkles:event-horizon" "libkqueue"
    }
    // Optimised, assertions live, `debug {}` blocks out — the build every nix
    // artifact uses. Neither `debug` (which compiles those blocks in) nor
    // `release` (which deletes assert *expressions*, side effects included).
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
 * Tier B end to end: the same loopback TCP echo as `callback-echo.d`, in
 * direct style (SPEC §7) — no callbacks, no state machine, no function
 * coloring. Each side is a fiber running blocking-looking code; every
 * `accept`/`connect`/`send`/`recv` parks the fiber on a submission and
 * resumes on its terminal completion, and buffers move in and come back
 * (`BufResult`). A stream closes when its owner ends, so the child that serves
 * a connection is given the stream itself (`spawnWith`).
 *
 * Compare `echo()` here with the six callbacks of `callback-echo.d`: same
 * kernel traffic, same completion loop underneath — the fiber tier is a
 * scheduler over tier A, not a second implementation.
 *
 * Backend-agnostic (`Sched` only); reports which `DefaultBackend` ran:
 *
 * ---
 * dub run --single fiber-echo.d -b checked               # platform default
 * dub run --single fiber-echo.d -b checked -c libkqueue  # kqueue via libkqueue
 * ---
 *
 * `-c libkqueue` needs the sparkles nix devshell (`libs "kqueue"`). Prints
 * `SKIP:` and exits 0 if the backend cannot open.
 */
module event_horizon_fiber_echo;

import core.lifetime : move;

import sparkles.base.logger : LogLevel, info, initLogger, warning;
import sparkles.base.buffer : SharedBuffer;
import sparkles.event_horizon.backend.select : DefaultBackend;
import sparkles.event_horizon.io;
import sparkles.event_horizon.net : ipv4;
import sparkles.event_horizon.sched : Sched;
import sparkles.event_horizon.scope_ : withScope;
import sparkles.event_horizon.socket : RingNet;

/// Backend this build resolved to (for ok/SKIP messages).
version (EventHorizonLibkqueue)
    enum backend = DefaultBackend.stringof ~ " (mheily/libkqueue)";
else
    enum backend = DefaultBackend.stringof;

static immutable ubyte[] payload = cast(immutable ubyte[]) "event horizon \xF0\x9F\x8C\x8C";

/// One connection's whole life, in direct style.
void echo(ref Stream conn)
{
    SharedBuffer!(ubyte, 4096) buf;
    buf.length = 4096;
    for (;;)
    {
        auto r = conn.recv(move(buf)); // parks; resumes on the completion
        buf = move(r.buf);             // the buffer comes back
        if (r.res.hasError || r.res.value == 0)
            return;                    // error / EOF
        buf.length = r.res.value;
        auto w = conn.send(move(buf));
        buf = move(w.buf);
        buf.length = 4096;
        if (w.res.hasError)
            return;
    }
}

int main()
{
    initLogger(LogLevel.info);

    Sched sched;
    auto created = Sched.create(sched);
    if (created.hasError)
    {
        warning(i"SKIP: $(backend) unavailable (errno $(created.error.code)) — $(created.error.context)");
        return 0;
    }
    scope (exit) sched.destroy();

    ushort port;
    bool verified;
    auto r = sched.run(() {
        auto net = RingNet(&sched);
        // Port 0: the system chooses one, and the listener knows it.
        auto listening = net.listen(ipv4("127.0.0.1", 0));
        assert(listening.hasValue, "no loopback listener");
        auto listener = move(listening.value);
        const at = listener.localAddress.value;
        port = at.port;

        const outcome = withScope!((ref sc) {
            // Server: accept one connection, serve it in a child fiber.
            sc.spawn(() {
                auto conn = listener.accept();
                if (conn.hasValue)
                    sc.spawnWith(move(conn.value), (ref Stream mine) { echo(mine); });
            });

            // Client (the scope's body): one round-trip.
            auto connected = net.connect(at);
            assert(connected.hasValue);
            auto client = move(connected.value);

            SharedBuffer!(ubyte, 4096) msg;
            msg ~= payload[];
            auto sent = client.send(move(msg));
            assert(!sent.res.hasError && sent.res.value == payload.length);

            SharedBuffer!(ubyte, 4096) back;
            back.length = 4096;
            auto got = client.recv(move(back));
            assert(!got.res.hasError && got.res.value == payload.length);
            verified = got.buf[][0 .. got.res.value] == payload[];
        })(sched);
        assert(!outcome.hasError);
    });
    assert(!r.hasError);

    assert(verified, "payload mismatch after the round-trip");
    info(i"ok: $(payload.length)-byte payload echoed through fibers over $(backend) (port $(port))");
    return 0;
}
