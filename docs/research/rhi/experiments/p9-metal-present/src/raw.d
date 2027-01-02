/**
What `CAMetalLayer` and Metal 4 do, with no presenter between: the observations
$(MREF presenter) is built on.
*/
module raw;

import core.atomic : atomicLoad;
import core.thread : Thread;
import core.time : msecs, seconds;
import std.stdio : writefln, writeln;
import std.conv : text;
import std.string : fromStringz;

import layer;
import nga;
import nga.metal.bindings;
import rig;

/// A raw layer on a device, the residency set on queue zero.
struct RawLayer
{
    Device* device;
    CAMetalLayer layer;
    MTLResidencySet residency;

    this(Device* device, CAMetalLayer layer, Uint32x2 size, uint count = 3, bool sync = true)
    {
        this.device = device;
        this.layer = layer;
        layer.setDevice(metalOf(device));
        layer.setPixelFormat(MTLPixelFormat.bgra8Unorm);
        layer.setFramebufferOnly(false); // the frames are read back
        layer.setMaximumDrawableCount(count);
        layer.setDisplaySyncEnabled(sync);
        layer.setDrawableSize(CGSize(size.x, size.y));
        residency = layer.residencySet;
        assert(residency, "no residency set");
        residency.retain();
        queueOf(device).addResidencySet(residency);
    }

    void detach()
    {
        waitIdle(device);
        queueOf(device).removeResidencySet(residency);
        residency.release();
    }
}

/// `nextDrawable`, retained past its autorelease pool, and the time it took.
CAMetalDrawable next(CAMetalLayer layer, out double ms)
{
    auto pool = AutoreleasePool.push();
    const t0 = nowMs();
    auto drawable = layer.nextDrawable;
    if (drawable) drawable.retain();
    ms = nowMs() - t0;
    return drawable;
}

/// The state of the session the run sees.
void environment(ref Desktop desktop)
{
    const main = CGMainDisplayID();
    uint count;
    uint[8] displays;
    CGGetActiveDisplayList(8, displays.ptr, &count);
    void* mode = CGDisplayCopyDisplayMode(main);
    writefln("session: on console %s, login done %s, screen locked %s; displays active %s, main asleep %s, refresh %.0f Hz",
        sessionFlag("kCGSSessionOnConsoleKey"), sessionFlag("kCGSessionLoginDoneKey"),
        sessionFlag("CGSSessionScreenIsLocked"), count, CGDisplayIsAsleep(main) != 0,
        mode ? CGDisplayModeGetRefreshRate(mode) : 0.0);
}

void describe(Window* w)
{
    writefln("  window: visible %s, occlusionState visible %s, miniaturized %s, wsi occluded %s, scale %.0f",
        w.native.isVisible, (w.native.occlusionState & 2) != 0, w.native.isMiniaturized, w.occluded,
        w.native.backingScaleFactor);
}

/// How many drawables a program can hold, and what the next call does.
void hold(ref Desktop desktop, Device* device)
{
    auto w = desktop.window("p9 hold");
    writeln("== the window's layer");
    describe(w);
    holdOn(desktop, device, w.layer);
    desktop.close(w);
    writeln("== a layer in no window");
    auto free = create!CAMetalLayer();
    holdOn(desktop, device, free);
    free.release();
}

private void holdOn(ref Desktop desktop, Device* device, CAMetalLayer layer)
{
    foreach (count; [3, 2])
    {
        writefln("hold: maximumDrawableCount %s, allowsNextDrawableTimeout YES", count);
        auto raw = RawLayer(device, layer, Uint32x2(640, 400), count);
        Ref!CAMetalDrawable[] held;
        void*[] distinct;
        foreach (i; 0 .. count + 5)
        {
            double ms;
            auto d = next(layer, ms);
            writefln("  nextDrawable #%s holding %s: %s in %.2f ms%s", i + 1, held.length, d ? "drawable" : "nil", ms,
                d ? "" : " (the one-second timeout)");
            if (!d) break;
            held ~= Ref!CAMetalDrawable(d);
            import std.algorithm : canFind;
            if (!distinct.canFind(cast(void*) d.texture)) distinct ~= cast(void*) d.texture;
        }
        writefln("  held %s drawables on %s textures", held.length, distinct.length);
        double ms;
        held[$ - 1].release();
        held = held[0 .. $ - 1];
        auto d = next(layer, ms);
        writefln("  after releasing one unpresented: %s in %.2f ms", d ? "drawable" : "nil", ms);
        if (d) d.release();
        foreach (x; held) x.release();
        size_t got;
        double worst = 0;
        void*[] textures;
        foreach (i; 0 .. 50)
        {
            d = next(layer, ms);
            if (ms > worst) worst = ms;
            if (!d) continue;
            ++got;
            import std.algorithm : canFind;
            auto t = cast(void*) d.texture;
            if (!textures.canFind(t)) textures ~= t;
            d.release();
        }
        writefln("  50 × acquire and release, none presented: %s drawables over %s textures, worst %.2f ms",
            got, textures.length, worst);
        raw.detach();
    }

    writeln("hold: allowsNextDrawableTimeout NO, a second thread calls nextDrawable");
    auto raw = RawLayer(device, layer, Uint32x2(640, 400), 2);
    layer.setAllowsNextDrawableTimeout(false);
    double ms;
    auto a = next(layer, ms), b = next(layer, ms);
    shared double took = -1;
    auto waiter = new Thread({
        import core.atomic : atomicStore;
        double t;
        auto d = next(layer, t);
        atomicStore(took, t);
        if (d) d.release();
    }).start();
    desktop.spin(1500.msecs);
    writefln("  after 1500 ms with both held: %s", atomicLoad(took) < 0 ? "still blocked" : "returned");
    a.release();
    waiter.join();
    writefln("  released one: the call returned after %.0f ms in all", atomicLoad(took));
    b.release();
    layer.setAllowsNextDrawableTimeout(true);
    raw.detach();
}

/// Plain frames: acquisition, completion and the presented handler.
void frames(ref Desktop desktop, Device* device, ref Scene scene, uint count = 30)
{
    auto w = desktop.window("p9 frames");
    desktop.spin(200.msecs);
    writefln("frames: %s", count);
    describe(w);
    auto raw = RawLayer(device, w.layer, Uint32x2(640, 400));
    double[] acquire, reached, handler, shownAfter;
    uint nils, called, shown, wrong;
    static struct Frame { double presentAt; Shown* shown; }
    Frame[] all;
    foreach (i; 0 .. count)
    {
        desktop.pump();
        double ms;
        auto d = next(w.layer, ms);
        acquire ~= ms;
        if (!d) { ++nils; continue; }
        auto target = Target(device, d.texture);
        const s = i % slots;
        auto commands = scene.record(s, target.renderView, target.handle, target.extent, i);
        auto record = watchPresented(d);
        auto point = scene.next();
        submitExtended(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: point), 0, d);
        const t = nowMs();
        d.present();
        d.release();
        waitTimeline(point);
        reached ~= nowMs() - t;
        all ~= Frame(t, record);
        wrong += scene.wrongPixels(s, target.extent, i) != 0;
    }
    desktop.spin(500.msecs);
    foreach (ref f; all)
    {
        if (atomicLoad(f.shown.calledAt) == 0) continue;
        ++called;
        handler ~= atomicLoad(f.shown.calledAt) * 1000 - f.presentAt;
        if (atomicLoad(f.shown.presentedTime) == 0) continue;
        ++shown;
        shownAfter ~= atomicLoad(f.shown.presentedTime) * 1000 - f.presentAt;
    }
    writefln("  presented %s, nil %s, wrong frames %s; handlers called %s, with a presentedTime %s", all.length, nils,
        wrong, called, shown);
    report("nextDrawable ms", acquire);
    report("present to timeline point ms", reached);
    report("present to handler ms", handler);
    report("present to presentedTime ms", shownAfter);
    describe(w);
    raw.detach();
    desktop.close(w);
}

/// A frame on a raw layer: what was handed over when.
struct Sent
{
    bool nil;
    double acquireMs = 0;
    double at = 0; /// when `present` returned
    TimelinePoint point;
    Shown* shown;
    Uint32x2 extent;
    uint slot;
}

/// Acquires, draws, submits with the drawable joined, presents, releases.
Sent send(ref RawLayer raw, ref Scene scene, ulong frame, uint burn = 0, bool readBack = false)
{
    Sent sent;
    auto d = next(raw.layer, sent.acquireMs);
    if (!d)
    {
        sent.nil = true;
        return sent;
    }
    auto target = Target(raw.device, d.texture);
    sent.slot = cast(uint)(frame % slots);
    sent.extent = target.extent;
    auto commands = scene.record(sent.slot, target.renderView, target.handle, target.extent, frame, burn, readBack);
    sent.shown = watchPresented(d);
    sent.point = scene.next();
    submitExtended(raw.device, SubmitDesc(commands: (&commands)[0 .. 1], completion: sent.point), 0, d);
    d.present();
    sent.at = nowMs();
    d.release();
    return sent;
}

private string relative(const Death* death, double t0)
    => death.happened ? text1(atomicLoad(death.at) * 1000 - t0) : "alive";

private string text1(double ms)
{
    import std.format : format;
    return format("%+.1f ms", ms);
}

/**
Who keeps a drawable and its texture alive: the program's last reference goes
while the submission that draws into it still runs.
*/
void lifetime(ref Desktop desktop, Device* device, ref Scene scene)
{
    const burn = scene.calibrate(120);
    enum Case { presented, signalled, committed, windowClosed, leasedWindowClosed }
    foreach (which; [Case.presented, Case.signalled, Case.committed, Case.windowClosed, Case.leasedWindowClosed])
    {
        auto outer = AutoreleasePool.push();
        auto w = desktop.window("p9 lifetime");
        auto raw = RawLayer(device, w.layer, Uint32x2(640, 400));
        auto layerDeath = watch(cast(void*) w.layer.get);
        foreach (i; 0 .. 3) // settles the layer first
            waitTimeline(send(raw, scene, i).point);
        double ms;
        auto d = next(w.layer, ms);
        if (!d)
        {
            writefln("lifetime: %s: nil after %.0f ms, not run", which, ms);
            raw.detach();
            desktop.close(w);
            continue;
        }
        auto pool = AutoreleasePool.push();
        auto drawableDeath = watch(cast(void*) d), textureDeath = watch(cast(void*) d.texture);
        if (which == Case.leasedWindowClosed)
        {
            desktop.close(w);
            desktop.spin(50.msecs);
        }
        auto target = Target(device, d.texture);
        auto commands = scene.record(3, target.renderView, target.handle, target.extent, 7, burn);
        auto shown = watchPresented(d);
        auto point = scene.next();
        const desc = SubmitDesc(commands: (&commands)[0 .. 1], completion: point);
        const t0 = nowMs();
        // `committed`: the queue never hears of the drawable.
        submitExtended(device, cast() desc, 0, which == Case.committed ? null : d);
        if (which != Case.signalled && which != Case.committed) d.present();
        const dropped = cast(void*) d.texture;
        d.release();
        pool.destroy(); // and the autoreleased texture
        // Whether the layer hands that texture out while the submission still runs.
        if (which != Case.leasedWindowClosed && which != Case.windowClosed)
        {
            uint asked;
            bool same, running = true;
            while (!same && running)
            {
                auto inner = AutoreleasePool.push();
                auto again = next(w.layer, ms);
                ulong reached;
                queryTimeline(scene.timeline, reached);
                running = reached < point.value;
                ++asked;
                if (!again) break;
                same = running && cast(void*) again.texture is dropped;
                again.release();
            }
            writefln("lifetime: %s: %s", which, same
                ? text("THE SAME TEXTURE came back at request ", asked, ", the submission still writing it")
                : text("its texture did not come back in ", asked, " requests, until the submission ended"));
        }
        if (which == Case.windowClosed) desktop.close(w);
        waitTimeline(point);
        const done = nowMs();
        desktop.spin(300.msecs);
        writefln("lifetime: %s, its last reference released %s the submission's end", which,
            text1(t0 - done));
        writefln("  from the completion: drawable deallocated %s, texture %s, layer %s", relative(drawableDeath, done),
            relative(textureDeath, done), relative(layerDeath, done));
        writefln("  wrong pixels %s, device lost %s, presented handler %s", scene.wrongPixels(3, target.extent, 7),
            deviceLost(device), !atomicLoad(shown.calledAt) ? "never called" : !atomicLoad(shown.presentedTime)
            ? "called, presentedTime 0" : "called, shown");
        waitIdle(device);
        queueOf(device).removeResidencySet(raw.residency);
        raw.residency.release();
        if (!w.gone)
        {
            w.layer.setDevice(null);
            desktop.close(w);
        }
        outer.destroy();
        desktop.spin(300.msecs);
        writefln("  after the set is removed and the window closed: drawable %s, texture %s, layer %s",
            relative(drawableDeath, done), relative(textureDeath, done), relative(layerDeath, done));
    }
}

/// What a completion point says about the display, and what each call costs.
void order(ref Desktop desktop, Device* device, ref Scene scene)
{
    auto w = desktop.window("p9 order");
    auto raw = RawLayer(device, w.layer, Uint32x2(640, 400));
    const burn = scene.calibrate(40);
    auto after = metalOf(device).newSharedEvent;
    double[] point, event, handler, shown, presentCall;
    uint eventFirst;
    foreach (i; 0 .. 12)
    {
        desktop.pump();
        double ms;
        auto d = next(w.layer, ms);
        if (!d) { writefln("  frame %s: nil after %.0f ms", i, ms); continue; }
        auto target = Target(device, d.texture);
        auto commands = scene.record(i % slots, target.renderView, target.handle, target.extent, i, burn, false);
        auto record = watchPresented(d);
        auto p = scene.next();
        const t0 = nowMs();
        submitExtended(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: p), 0, d);
        queueOf(device).signalEvent(after, i + 1); // behind `signalDrawable`
        const t1 = nowMs();
        d.present();
        presentCall ~= nowMs() - t1;
        d.release();
        waitTimeline(p);
        point ~= nowMs() - t0;
        after.waitUntilSignaledValue(i + 1, 1000);
        event ~= nowMs() - t0;
        const calledBefore = atomicLoad(record.calledAt) != 0;
        eventFirst += !calledBefore;
        desktop.spin(60.msecs);
        if (atomicLoad(record.calledAt)) handler ~= atomicLoad(record.calledAt) * 1000 - t0;
        if (atomicLoad(record.presentedTime)) shown ~= atomicLoad(record.presentedTime) * 1000 - t0;
    }
    writeln("order: a 40 ms job before each frame; times from the submit");
    report("present() call ms", presentCall);
    report("completion point observed ms", point);
    report("event signalled behind signalDrawable observed ms", event);
    report("presented handler ms", handler);
    report("presentedTime ms", shown);
    writefln("  frames whose event was observed before the presented handler ran: %s", eventFirst);
    after.release();
    raw.detach();
    desktop.close(w);
}

/// Whether the layer gets its drawable back from each way of not presenting.
void discards(ref Desktop desktop, Device* device, ref Scene scene)
{
    foreach (which; ["waited for, drawn into, signalled", "drawn into, neither waited for nor signalled",
            "waited for only"])
    {
        auto w = desktop.window("p9 discards");
        auto raw = RawLayer(device, w.layer, Uint32x2(640, 400), 2);
        uint nils;
        double worst = 0;
        foreach (i; 0 .. 20)
        {
            double ms;
            auto d = next(w.layer, ms);
            if (ms > worst) worst = ms;
            if (!d) { ++nils; break; }
            auto target = Target(device, d.texture);
            auto point = scene.next();
            if (which == "waited for only")
            {
                queueOf(device).waitForDrawable(d);
                submit(device, SubmitDesc(completion: point));
            }
            else
            {
                auto commands = scene.record(i % slots, target.renderView, target.handle, target.extent, i, 0, false);
                submitExtended(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: point), 0,
                    which[0] == 'w' ? d : null);
            }
            waitTimeline(point);
            d.release();
        }
        writefln("discards: %s: 20 rounds over 2 drawables, nil %s, worst nextDrawable %.2f ms", which, nils, worst);
        raw.detach();
        desktop.close(w);
    }
}

/// `drawableSize` under leases, in flight, at zero and past the limit.
void resize(ref Desktop desktop, Device* device, ref Scene scene)
{
    writeln("resize:");
    auto w = desktop.window("p9 resize");
    writefln("  drawableSize before anyone sets it: %s; the window is %s pixels", w.layer.drawableSize, w.metrics.physicalSize);
    w.native.setContentSize(CGSize(400, 260));
    desktop.spin(100.msecs);
    writefln("  after the window grew to %s pixels: %s", w.metrics.physicalSize, w.layer.drawableSize);
    auto raw = RawLayer(device, w.layer, Uint32x2(640, 400));
    w.native.setContentSize(CGSize(320, 200));
    desktop.spin(100.msecs);
    writefln("  set to 640 × 400, then the window shrank: %s", w.layer.drawableSize);

    double ms;
    auto old = next(w.layer, ms);
    w.layer.setDrawableSize(CGSize(800, 520));
    auto fresh = next(w.layer, ms);
    writefln("  held across a resize: the old drawable is still %s × %s, the next is %s × %s (%.2f ms)",
        old.texture.width, old.texture.height, fresh.texture.width, fresh.texture.height, ms);
    foreach (i, d; [Ref!CAMetalDrawable(old), Ref!CAMetalDrawable(fresh)])
    {
        auto target = Target(device, d.texture);
        auto commands = scene.record(cast(uint) i, target.renderView, target.handle, target.extent, i);
        auto point = scene.next();
        submitExtended(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: point), 0, d);
        d.present();
        d.release();
        waitTimeline(point);
        check(!scene.wrongPixels(cast(uint) i, target.extent, i), i ? "the new size draws right" : "the old drawable draws right");
    }
    foreach (size; [CGSize(0, 0), CGSize(640, 0), CGSize(1, 1), CGSize(20_000, 20_000)])
    {
        w.layer.setDrawableSize(size);
        auto d = next(w.layer, ms);
        writefln("  drawableSize %s × %s reads back %s × %s: %s in %.2f ms", size.width, size.height,
            w.layer.drawableSize.width, w.layer.drawableSize.height, d ? "a drawable" : "nil", ms);
        if (d) d.release();
    }
    // A new size every frame, with up to three submissions running.
    const burn = scene.calibrate(4);
    Death*[] textures;
    double[] acquire;
    uint wrong, nils;
    Sent[slots] sent;
    foreach (i; 0 .. 60)
    {
        auto pool = AutoreleasePool.push();
        const s = i % slots;
        if (sent[s].point.semaphore)
        {
            waitTimeline(sent[s].point);
            wrong += scene.wrongPixels(s, sent[s].extent, i - slots) != 0;
        }
        w.layer.setDrawableSize(CGSize(400 + i * 4, 300 + i * 2));
        sent[s] = send(raw, scene, i, burn, true);
        acquire ~= sent[s].acquireMs;
        nils += sent[s].nil;
    }
    waitIdle(device);
    writefln("  60 frames, each at a size of its own, several in flight: nil %s, wrong %s", nils, wrong);
    report("nextDrawable ms", acquire);
    raw.detach();
    desktop.close(w);
}

/// Frames in every state a window can be in.
void visibility(ref Desktop desktop, Device* device, ref Scene scene)
{
    auto w = desktop.window("p9 visibility");
    auto raw = RawLayer(device, w.layer, Uint32x2(640, 400));
    void frames(string state)
    {
        writefln("visibility: %s", state);
        describe(w);
        double[] acquire;
        Shown*[] shown;
        uint nils;
        foreach (i; 0 .. 8)
        {
            desktop.pump();
            auto sent = send(raw, scene, i);
            acquire ~= sent.acquireMs;
            if (sent.nil) { ++nils; if (nils == 2) break; continue; }
            waitTimeline(sent.point);
            shown ~= sent.shown;
        }
        desktop.spin(400.msecs);
        uint called, visible;
        foreach (s; shown)
        {
            called += atomicLoad(s.calledAt) != 0;
            visible += atomicLoad(s.presentedTime) != 0;
        }
        writefln("  presented %s, nil %s, handlers called %s, with a presentedTime %s", shown.length, nils, called, visible);
        report("nextDrawable ms", acquire);
    }
    desktop.spin(200.msecs);
    frames("ordered front");
    w.native.orderOut(null);
    desktop.spin(200.msecs);
    frames("ordered out");
    w.native.orderFrontRegardless();
    desktop.spin(200.msecs);
    frames("ordered front again");
    w.native.miniaturize(null);
    desktop.spin(1200.msecs);
    frames("miniaturized");
    w.native.deminiaturize(null);
    desktop.spin(1200.msecs);
    frames("deminiaturized");
    raw.detach();
    desktop.close(w);
}

/// Two windows on one device, one of them starved.
void two(ref Desktop desktop, Device* device, ref Scene scene)
{
    auto a = desktop.window("p9 two a"), b = desktop.window("p9 two b", 400, 240);
    auto ra = RawLayer(device, a.layer, Uint32x2(640, 400)), rb = RawLayer(device, b.layer, Uint32x2(800, 480));
    writefln("two: the residency sets differ: %s", cast(void*) ra.residency !is cast(void*) rb.residency);
    double ms;
    Ref!CAMetalDrawable[3] held;
    foreach (ref d; held) d = Ref!CAMetalDrawable(next(a.layer, ms));
    auto sent = send(rb, scene, 0, 0, true);
    writefln("  with all three of A's drawables held: B's nextDrawable took %.2f ms, nil %s", sent.acquireMs, sent.nil);
    if (!sent.nil) waitTimeline(sent.point); // the loop reuses its slot
    foreach (d; held) if (d.get) d.release();
    uint wrong, nils;
    foreach (i; 0 .. 40)
    {
        desktop.pump();
        auto s = send(i & 1 ? ra : rb, scene, i, 0, true);
        if (s.nil) { ++nils; continue; }
        waitTimeline(s.point);
        wrong += scene.wrongPixels(s.slot, s.extent, i) != 0;
    }
    writefln("  40 frames, A and B in turn on one queue: nil %s, wrong %s", nils, wrong);
    raw_detach(ra, rb);
    desktop.close(a);
    desktop.close(b);
}

private void raw_detach(ref RawLayer a, ref RawLayer b)
{
    a.detach();
    b.detach();
}

/// Frames as fast as the layer lets them, per setting.
void pacing(ref Desktop desktop, Device* device, ref Scene scene)
{
    foreach (sync; [true, false])
        foreach (count; [3, 2])
        {
            auto w = desktop.window("p9 pacing");
            desktop.spin(200.msecs);
            auto raw = RawLayer(device, w.layer, Uint32x2(640, 400), count, sync);
            Sent[slots] ring;
            Shown*[] shown;
            double[] acquire;
            uint nils;
            const t0 = nowMs();
            foreach (i; 0 .. 120)
            {
                desktop.pump();
                if (ring[i % slots].point.semaphore) waitTimeline(ring[i % slots].point);
                ring[i % slots] = send(raw, scene, i);
                acquire ~= ring[i % slots].acquireMs;
                if (ring[i % slots].nil) { if (++nils == 3) break; continue; }
                shown ~= ring[i % slots].shown;
            }
            const elapsed = nowMs() - t0;
            desktop.spin(200.msecs);
            double[] intervals;
            double last = 0;
            uint dropped;
            foreach (s; shown)
            {
                const t = atomicLoad(s.presentedTime) * 1000;
                if (t == 0) { ++dropped; continue; }
                if (last) intervals ~= t - last;
                last = t;
            }
            writefln("pacing: displaySyncEnabled %s, maximumDrawableCount %s: %s frames in %.0f ms (%.0f/s), nil %s, without a presentedTime %s",
                sync, count, shown.length, elapsed, shown.length / elapsed * 1000, nils, dropped);
            report("nextDrawable ms", acquire);
            report("presentedTime interval ms", intervals);
            raw.detach();
            desktop.close(w);
        }
}

/**
The layer's calls from a second thread. Under Xcode's Main Thread Checker
(`run.sh threads`), a call AppKit confines reports itself on stderr; the last
ones are the control.
*/
void threads(ref Desktop desktop, Device* device, ref Scene scene)
{
    import std.stdio : stderr;
    auto w = desktop.window("p9 threads");
    writeln("threads: layer calls off the main thread");
    auto worker = new Thread({
        auto raw = RawLayer(device, w.layer, Uint32x2(640, 400)); // every setter
        foreach (i; 0 .. 5)
        {
            w.layer.setDrawableSize(CGSize(640 + i, 400));
            auto s = send(raw, scene, i, 0, true);
            if (s.nil) { writeln("  nil"); continue; }
            waitTimeline(s.point);
            check(!scene.wrongPixels(s.slot, s.extent, i), "a frame acquired and presented off the main thread");
        }
        raw.detach();
        w.layer.setDevice(null);
        stderr.writeln("== control: NSWindow off the main thread ==");
        cast(void) w.native.backingScaleFactor;
        cast(void) w.native.occlusionState;
        cast(void) w.native.isMiniaturized;
        cast(void) w.native.isVisible;
    });
    worker.start();
    while (worker.isRunning) desktop.pump(5.msecs);
    worker.join();
    desktop.close(w);
}

/// Calls in an order Apple forbids, one per process: what validation says.
void misuse(ref Desktop desktop, Device* device, ref Scene scene, string which)
{
    auto w = desktop.window("p9 misuse");
    auto raw = RawLayer(device, w.layer, Uint32x2(640, 400));
    double ms;
    auto d = next(w.layer, ms);
    auto target = Target(device, d.texture);
    auto commands = scene.record(0, target.renderView, target.handle, target.extent, 0);
    auto point = scene.next();
    auto desc = SubmitDesc(commands: (&commands)[0 .. 1], completion: point);
    writefln("misuse: %s", which);
    final switch (which)
    {
        case "no-signal": submit(device, desc); d.present(); break;
        case "double-signal": submitExtended(device, desc, 0, d); queueOf(device).signalDrawable(d); d.present(); break;
        case "signal-after-present": d.present(); submitExtended(device, desc, 0, d); break;
        case "double-present": submitExtended(device, desc, 0, d); d.present(); d.present(); break;
    }
    const e = waitTimeline(point, 2_000_000_000);
    writefln("  the submission: %s, wrong pixels %s, device lost %s", e, scene.wrongPixels(0, target.extent, 0), deviceLost(device));
    d.release();
    raw.detach();
    desktop.close(w);
}

/// How often a feedback handler runs when its options are committed again.
void feedback(ref Desktop desktop, Device* device, ref Scene scene)
{
    import nga.metal.state : st;
    auto queue = &st(device).queues[0];
    const commits = atomicLoad(queue.commits), feedbacks = atomicLoad(queue.feedbacks);
    TimelinePoint point;
    foreach (i; 0 .. 5)
    {
        auto commands = scene.record(0, null, null, Uint32x2(0, 0), 0, 1000);
        point = scene.next();
        submit(device, SubmitDesc(commands: (&commands)[0 .. 1], completion: point));
        waitTimeline(point);
    }
    desktop.spin(300.msecs);
    writefln("feedback: %s commits completed, handler calls %s", atomicLoad(queue.commits) - commits,
        atomicLoad(queue.feedbacks) - feedbacks);
}
