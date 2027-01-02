/// The presenter under RHW1–RHW9's conditions.
module checks;

import core.thread : Thread;
import core.time : msecs, seconds;
import std.stdio : writefln, writeln;

import layer;
import nga;
import presenter;
import rig;

/// Draws and presents one frame; its slot's checks are the caller's.
private PresentResult frame(ref Presenter p, ref Scene scene, ref Lease lease, ulong n, uint burn = 0,
    bool borrowed = true)
{
    auto commands = scene.record(cast(uint)(n % slots), lease.view, lease.texture, lease.extent, n, burn);
    return p.present(lease, SubmitDesc(commands: (&commands)[0 .. 1], completion: scene.next()), borrowed);
}

/// RHW2: what an acquire answers, and how long it takes to.
void acquires(ref Desktop desktop, Device* device, ref Scene scene)
{
    writeln("acquire:");
    auto w = desktop.window("p9 acquire");
    Presenter p, q;
    Lease a, b, c;
    check(p.create(device, w.layer, PresenterDesc(drawables: 2, readable: true)) == GpuError.none, "a presenter");
    check(q.create(device, w.layer, PresenterDesc()) != GpuError.none, "a second presenter of the window is refused");
    const size = Uint32x2(640, 400);
    check(p.acquire(Uint32x2(0, 400), 1.seconds, a) == AcquireStatus.paused && p.stats.configurations == 0,
        "no area: paused, with no native call");
    check(p.acquire(Uint32x2(20_000, 20_000), 1.seconds, a) == AcquireStatus.invalidArgument,
        "an extent the layer does not take is refused");
    AcquireStatus other;
    new Thread({ Lease l; other = p.acquire(size, 1.seconds, l); }).start().join();
    check(other == AcquireStatus.invalidArgument, "another thread is refused");

    check(p.acquire(size, 1.seconds, a) == AcquireStatus.ok, "the first drawable");
    check(p.acquire(size, 1.seconds, b) == AcquireStatus.ok, "the second");
    auto t = nowMs();
    check(p.acquire(size, 1.seconds, c) == AcquireStatus.timeout, "the program's leases hold every drawable: timeout");
    writefln("    after %.3f ms of a 1000 ms timeout", nowMs() - t);

    frame(p, scene, a, 0);
    frame(p, scene, b, 1);

    // The layer's own delay, about one refresh per request in this session.
    foreach (ms; [0, 1, 2, 4])
    {
        uint timeouts, acquired;
        double[] took;
        foreach (i; 0 .. 20)
        {
            t = nowMs();
            const s = p.acquire(size, ms.msecs, c);
            took ~= nowMs() - t;
            timeouts += s == AcquireStatus.timeout;
            if (s == AcquireStatus.ok) { ++acquired; p.discard(c); }
        }
        writefln("    timeout %s ms, 20 acquires: timeouts %s, leases %s", ms, timeouts, acquired);
        report("  elapsed ms", took);
    }
    check(p.stats.lateAnswers > 0, "answers that came after a timeout were used by a later acquire");

    // INJECTED: a `nextDrawable` that takes 600 ms, as an exhausted pool's may.
    while (p.acquire(size, 1.seconds, c) != AcquireStatus.ok) {}
    p.discard(c); // no request is outstanding now
    const late = p.stats.lateAnswers;
    p.stallHelper(600);
    foreach (ms; [0, 5, 50])
    {
        t = nowMs();
        const s = p.acquire(size, ms.msecs, c);
        const took = nowMs() - t;
        writefln("    injected 600 ms stall, timeout %s ms: %s after %.2f ms", ms, s, took);
        check(s == AcquireStatus.timeout && took < ms + 20, "timeout, on time");
    }
    t = nowMs();
    const s = p.acquire(size, 5.seconds, c);
    writefln("    injected 600 ms stall, timeout 5000 ms: %s after %.0f ms", s, nowMs() - t);
    check(s == AcquireStatus.ok && p.stats.lateAnswers == late + 1, "the same request's answer is used");
    p.discard(c);

    // An answer made before a resize.
    const stale = p.stats.staleAnswers;
    check(p.acquire(size, 0.msecs, c) == AcquireStatus.timeout, "a request left with the helper");
    Thread.sleep(50.msecs); // its answer is ready, at the old size
    check(p.acquire(Uint32x2(660, 410), 2.seconds, c) == AcquireStatus.ok && c.extent == Uint32x2(660, 410)
        && p.stats.staleAnswers == stale + 1, "the answer of the old size is dropped, a new one leased");
    p.discard(c);

    waitIdle(device);
    check(p.acquire(size, 2.seconds, a) == AcquireStatus.ok, "another");
    const g = a.generation;
    check(p.acquire(Uint32x2(700, 420), 2.seconds, b) == AcquireStatus.ok && b.extent.x == 700 && b.generation == g + 1,
        "a new extent is a new generation");
    check(a.extent.x == 640 && frame(p, scene, a, 0).presentation == PresentOutcome.enqueued,
        "a lease of the old generation is still presentable");
    frame(p, scene, b, 1);
    waitIdle(device);
    check(!scene.wrongPixels(0, size, 0) && !scene.wrongPixels(1, Uint32x2(700, 420), 1), "both draw right");
    double helperMs;
    p.stallHelper(600);
    check(p.acquire(size, 0.msecs, c) == AcquireStatus.timeout, "a request left with the helper");
    desktop.spin(50.msecs); // the helper is inside the call
    check(p.destroy(helperMs) == Destroyed.released, "destruction releases");
    writefln("    destruction joined the stalled helper in %.0f ms", helperMs);
    desktop.close(w);
}

/// RHW9: every exit gives the drawable back, over two drawables.
void exits(ref Desktop desktop, Device* device, ref Scene scene)
{
    writeln("exits:");
    auto w = desktop.window("p9 exits");
    Presenter p;
    p.create(device, w.layer, PresenterDesc(drawables: 2, readable: true));
    const size = Uint32x2(640, 400);
    const before = scene.value;
    Lease lease;
    uint ok;
    foreach (i; 0 .. 20)
        if (p.acquire(size, 1500.msecs, lease) == AcquireStatus.ok) { ++ok; p.discard(lease); }
    check(ok == 20 && scene.value == before, "20 discards, no submission");
    ok = 0;
    uint wrong;
    foreach (i; 0 .. 20)
        if (p.acquire(size, 1500.msecs, lease) == AcquireStatus.ok)
        {
            const r = frame(p, scene, lease, i, 0, false);
            ok += r.submission == GpuError.none && r.presentation == PresentOutcome.notAttempted;
            waitTimeline(TimelinePoint(scene.timeline, scene.value));
            wrong += scene.wrongPixels(i % slots, size, i) != 0;
        }
    check(ok == 20 && !wrong, "20 accepted submissions never presented: each point reached, each frame right");
    ok = 0;
    foreach (i; 0 .. 20)
        if (p.acquire(size, 1500.msecs, lease) == AcquireStatus.ok)
        {
            ok += frame(p, scene, lease, i).presentation == PresentOutcome.enqueued;
            waitTimeline(TimelinePoint(scene.timeline, scene.value));
        }
    check(ok == 20, "20 frames presented after them");
    // Both drawables in submissions that run and are never presented.
    const burn = scene.calibrate(120);
    Lease other;
    check(p.acquire(size, 1.seconds, lease) == AcquireStatus.ok && p.acquire(size, 1.seconds, other) == AcquireStatus.ok,
        "two leases");
    frame(p, scene, lease, 0, burn, false);
    const first = scene.value;
    frame(p, scene, other, 1, burn, false);
    check(p.acquire(size, 0.msecs, lease) == AcquireStatus.timeout, "both still written: an acquire of no wait times out");
    const t = nowMs();
    const s = p.acquire(size, 2.seconds, lease);
    ulong reached;
    queryTimeline(scene.timeline, reached);
    writefln("    an acquire of 2000 ms: %s after %.0f ms", s, nowMs() - t);
    check(s == AcquireStatus.ok && reached >= first, "it waited for the submission that wrote one");
    p.discard(lease);
    waitIdle(device);
    check(!scene.wrongPixels(0, size, 0) && !scene.wrongPixels(1, size, 1), "both frames right");
    writefln("    timeouts %s, configurations %s", p.stats.timeouts, p.stats.configurations);
    double helperMs;
    p.destroy(helperMs);
    desktop.close(w);
}

/// RHW7, RHW9: a loss at each point of a frame, and the same window after it.
/// Makes and destroys devices of its own.
void losses(ref Desktop desktop)
{
    enum Where { beforeSubmit, whileRunning, beforePresent }
    foreach (where; [Where.beforeSubmit, Where.whileRunning, Where.beforePresent])
        foreach (destroyIt; [false, true])
        {
            writefln("loss: %s, then the presenter is %s", where, destroyIt ? "destroyed" : "reattached");
            auto w = desktop.window("p9 loss");
            auto device = cast(Device*) createDevice().device;
            Scene scene;
            scene.create(device);
            const burn = scene.calibrate(150);
            Presenter p;
            p.create(device, w.layer, PresenterDesc(readable: true));
            const size = Uint32x2(640, 400);
            Lease lease, kept;
            check(p.acquire(size, 1500.msecs, lease) == AcquireStatus.ok
                && frame(p, scene, lease, 0, burn).presentation == PresentOutcome.enqueued, "a frame in flight");
            check(p.acquire(size, 1500.msecs, kept) == AcquireStatus.ok
                && p.acquire(size, 1500.msecs, lease) == AcquireStatus.ok, "two leases");
            // An answer of the lost device, which a reattached presenter must drop.
            Lease none;
            check(p.acquire(size, 0.msecs, none) == AcquireStatus.timeout, "a request left with the helper");
            Thread.sleep(50.msecs);
            if (where == Where.beforePresent) injectDeviceLossNow(device);
            else injectDeviceLoss(device, 1, where == Where.whileRunning);
            const r = frame(p, scene, lease, 1, burn);
            if (where == Where.whileRunning)
                check(r.submission == GpuError.none && r.presentation == PresentOutcome.enqueued,
                    "the submission was accepted before the loss: accepted, enqueued");
            else
                check(r.submission == GpuError.deviceLost && r.presentation == PresentOutcome.deviceLost,
                    "the submission is uncertain: device lost, both outcomes");
            check(p.acquire(size, 1500.msecs, lease) == AcquireStatus.deviceLost, "the next acquire: device lost");
            auto next = cast(Device*) createDevice().device;
            double helperMs;
            const t0 = nowMs();
            if (destroyIt)
            {
                check(p.destroy(helperMs) == Destroyed.parked, "destroyed before the drain: parked");
                check(p.releaseParked() == GpuError.deviceLost, "parked state stays before the drain");
            }
            else
                check(p.reattach(next) == GpuError.deviceLost, "reattaching before the drain: device lost");
            check(waitIdle(device) == GpuError.deviceLost && deviceDrained(device), "waitIdle drains it");
            const drained = nowMs();
            if (destroyIt)
                check(p.releaseParked() == GpuError.none, "parked state is released after the drain");
            else
                check(p.reattach(next) == GpuError.none, "reattached after the drain");
            scene.destroy();
            destroyDevice(device);
            Presenter fresh;
            if (destroyIt)
                check(fresh.create(next, w.layer, PresenterDesc(readable: true)) == GpuError.none,
                    "a new presenter takes the window");
            auto now = destroyIt ? &fresh : &p;
            scene.create(next);
            uint good;
            double first;
            foreach (i; 0 .. 10)
                if (now.acquire(size, 1500.msecs, lease) == AcquireStatus.ok)
                {
                    frame(*now, scene, lease, i);
                    if (!i) first = nowMs();
                    waitTimeline(TimelinePoint(scene.timeline, scene.value));
                    good += scene.wrongPixels(i % slots, size, i) == 0;
                }
            check(good == 10, "10 frames in the same window on the new device, each right");
            if (!destroyIt)
                check(p.stats.staleAnswers == 1, "the lost device's answer was dropped");
            writefln("    drain %.0f ms after the loss was handled; drained to the next frame handed over %.1f ms",
                drained - t0, first - drained);
            check(now.destroy(helperMs) == Destroyed.released, "destruction releases");
            waitIdle(next);
            scene.destroy();
            destroyDevice(next);
            desktop.close(w);
        }
}

/// Everything at once: resizes, pauses, a loss, two frames in flight.
void run(ref Desktop desktop, uint frames)
{
    writefln("run: %s frames", frames);
    auto w = desktop.window("p9 run");
    auto device = cast(Device*) createDevice().device;
    Scene scene;
    scene.create(device);
    Presenter p;
    p.create(device, w.layer, PresenterDesc(readable: true));
    TimelinePoint[slots] done;
    Uint32x2[slots] extents;
    ulong[slots] drawn;
    uint verified, wrong, paused, recovered, timeouts;
    double[] acquire, recovery;
    void settle(size_t s)
    {
        if (!done[s].semaphore) return;
        if (waitTimeline(done[s]) == GpuError.none)
        {
            ++verified;
            wrong += scene.wrongPixels(cast(uint) s, extents[s], drawn[s]) != 0;
        }
        done[s] = TimelinePoint.init;
    }
    foreach (i; 0 .. frames)
    {
        desktop.pump();
        const wide = i / 30 % 2;
        auto size = wide ? Uint32x2(800, 520) : Uint32x2(640, 400);
        if (i >= 50 && i < 55) size = Uint32x2(0, 0);
        const s = i % slots;
        settle(s);
        Lease lease;
        const t = nowMs();
        auto status = p.acquire(size, 1500.msecs, lease);
        if (status == AcquireStatus.paused) { ++paused; continue; }
        if (status == AcquireStatus.timeout) { ++timeouts; continue; }
        acquire ~= nowMs() - t;
        if (i == frames / 2) injectDeviceLoss(device);
        const r = frame(p, scene, lease, i);
        if (r.submission == GpuError.deviceLost)
        {
            const t0 = nowMs();
            auto old = device;
            waitIdle(old);
            device = cast(Device*) createDevice().device;
            check(p.reattach(device) == GpuError.none, "reattached");
            scene.destroy();
            destroyDevice(old);
            scene.create(device);
            done[] = TimelinePoint.init;
            recovery ~= nowMs() - t0;
            ++recovered;
            continue;
        }
        done[s] = TimelinePoint(scene.timeline, scene.value);
        extents[s] = lease.extent.x ? lease.extent : size;
        drawn[s] = i;
    }
    foreach (s; 0 .. slots) settle(s);
    writefln("  verified %s, wrong %s, paused %s, timeouts %s, losses recovered %s", verified, wrong, paused, timeouts, recovered);
    writefln("  acquired %s, enqueued %s, configurations %s, stale answers %s", p.stats.acquired, p.stats.enqueued,
        p.stats.configurations, p.stats.staleAnswers);
    report("acquire ms", acquire);
    report("rebuild ms", recovery);
    double helperMs;
    check(p.destroy(helperMs) == Destroyed.released && !wrong && recovered == 1 && paused == 5, "the run");
    waitIdle(device);
    scene.destroy();
    destroyDevice(device);
    desktop.close(w);
}
