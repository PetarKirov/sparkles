/**
The prototype viewer: hosts one layout prototype (the `adapter` module this
configuration compiles) through `sparkles:ui-app` — the native arm (`wsi` +
`ui-vulkan`) or the terminal — and shows its pages live, under resize, with an
inspector.

The viewer is the waist's host half (`waist`): it hands the prototype a
`Surface`, the frame's events in surface units, the clock and a
`TextMeasure`, and lowers the `Scene` it gets back onto the arm's canvas. The
whole frame (prototype and lowering) runs in the host's draw phase, the only
place a canvas call is valid, so a frame is laid out for the size that frame
is drawn at.
*/
module viewer;

import core.time : MonoTime;
import std.format : format;
import std.stdio : File, stderr;

import sparkles.core_cli.args : Command, Flatten, Option, RunExpected;
import sparkles.input : Event, Key, KeyEvent, PointerAction, PointerEvent, ResizeEvent, WheelEvent;
import sparkles.profiling.zones : cpuZone;
import sparkles.ui_app.gui_options : GuiOptions, NativeOptions;
import sparkles.ui_app.host : PointerUnit, RunConfig;

import waist;
import adapter : Proto;

/// The viewer's command line.
@(Command("proto-viewer",
    shortDescription: "Shows a sparkles:ui layout prototype's pages live, under resize, with an inspector."))
struct ViewerCli
{
    @(Option("proto", description: "The prototype: what this build hosts (" ~ Proto.name ~ ")."))
    string proto = Proto.name;
    @(Option("page", description: "The page to open; --list-pages lists them."))
    string page;
    @(Option("list-pages", description: "List the prototype's pages and exit."))
    bool listPages;
    @(Option("unit", description: "Lay out in px (proportional text) or cells; default: the page's own."))
    string unit;
    @(Option("width", description: "Lay out at this surface width (in the unit) instead of the window's."))
    int width;
    @(Option("height", description: "Lay out at this surface height (in the unit) instead of the window's."))
    int height;
    @(Option("sweep", placeholder: "FROM:TO:STEP",
        description: "Lay out at each width FROM, FROM+STEP, … TO, one a frame, then exit (deterministic, headless)."))
    string sweep;
    @(Option("shot-at", placeholder: "W[,W…]",
        description: "With --sweep: capture the frame at each of these widths into --shot-dir."))
    string shotAt;
    @(Option("shot-dir", description: "Where --shot-at writes <page>-<unit>-<width>.png."))
    string shotDir = "out";
    @(Option("dump", placeholder: "PATH", description: "Write each frame's layout to PATH as JSON lines."))
    string dump;
    @(Option("inspect", description: "Start with the inspector on."))
    bool inspect;
    @(Option("no-hud", description: "Start with the HUD hidden."))
    bool noHud;
    @(Option("golden", placeholder: "PATH", description: "Overlay a JSON golden of expected rects (goldens/*.json)."))
    string golden;
    @(Option("speed", description: "The clock's speed: 1 real time, 0.1 slow motion."))
    double speed = 1;
    @(Option("paused", description: "Start with the clock paused (F8 steps a frame)."))
    bool paused;
    @(Option("pointer", placeholder: "X,Y",
        description: "Move the pointer here (window pixels, cells on a terminal) on the first frame: hover, scripted."))
    string pointer;
    @(Option("click", placeholder: "X,Y", description: "Click here on the second frame (window pixels or cells)."))
    string click;
    @(Option("clock-step", description: "Advance the clock this many ms a frame instead of real time (deterministic)."))
    int clockStep;

    @Flatten("GUI Options")
    GuiOptions gui = GuiOptions(windowWidth: 160, windowHeight: 45);

    @Flatten("Native Window Options")
    NativeOptions native;

    RunExpected!void run()
    {
        import sparkles.core_cli.args : failRun, ranOk;
        import sparkles.ui_app.run : asRunResult, run;
        import sparkles.ui_app.run_app : probedPolicy;

        if (proto != Proto.name)
            return failRun(format("this build hosts %s; build the %s configuration (dub build -c %s)",
                Proto.name, proto, proto));
        if (listPages)
        {
            foreach (p; Proto.pages)
                stderr.writefln("%-14s %s", p.name, p.title);
            return ranOk();
        }
        Viewer!Proto v;
        if (const why = v.configure(this))
            return failRun(why);
        RunConfig cfg = {
            gui: gui,
            native: native,
            motion: true,
            pointerUnit: PointerUnit.pixels,
        };
        cast(void) cfg.app.name.assign("Prototype Viewer");
        cast(void) cfg.app.id.assign("dev.petar_kirov.sparkles.proto_viewer");
        cfg.title = v.windowTitle;
        const outcome = run!(
            (ref h) { v.present(h); },
            (ref h, in Event e) { v.handle(h, e); },
            (ref h) { v.draw(h); },
        )(cfg, probedPolicy(cfg.gui));
        v.finish();
        if (v.failure.length)
            return failRun(v.failure);
        return asRunResult(outcome, "proto-viewer");
    }
}


// ── text measurement, backed by the canvas ──────────────────────────────────

/**
`TextMeasure` over the Vulkan canvas: a run's advance is the interface face's
shaped advance at exactly that em (`interfaceSizeStep` + `interfaceWidthPx`),
the path `interfaceTextPx` then draws with; metrics are its `hhea` set.
Cached per (run, size) for the run, since layout asks the same run many times.
*/
struct CanvasMeasure(C)
{
    C* canvas;
    private int[ulong] advances;
    private int[3][int] metrics;
    ulong asked, shaped;

    int advance(scope const(char)[] run, int size64) @system
    {
        asked++;
        ulong h = 0xcbf29ce484222325 ^ cast(ulong) size64;
        foreach (c; run)
            h = (h ^ c) * 0x100000001b3;
        if (auto p = h in advances)
            return *p;
        shaped++;
        const step = canvas.interfaceSizeStep(size64);
        const w = step >= 0 ? canvas.interfaceWidthPx(run, step, false) : -1;
        const a = w >= 0 ? cast(int) (w * 64 + 0.5) : cast(int) (codePoints(run) * size64 / 2);
        advances[h] = a;
        return a;
    }

    FontMetrics metricsAt(int size64) @system
    {
        if (auto p = size64 in metrics)
            return FontMetrics((*p)[0], (*p)[1], (*p)[2]);
        auto m = canvas.interfaceSizeMetrics(size64);
        if (m[0] == 0)
            m = [size64 * 4 / 5, size64 / 5, 0];
        metrics[size64] = m;
        return FontMetrics(m[0], m[1], m[2]);
    }

    private static int advanceThunk(const(void)* ctx, scope const(char)[] run, int size64) @system
        => (cast(CanvasMeasure*) ctx).advance(run, size64);
    private static FontMetrics metricsThunk(const(void)* ctx, int size64) @system
        => (cast(CanvasMeasure*) ctx).metricsAt(size64);

    /// The waist's view of this. Measurement is declared pure there: see `TextMeasure`.
    TextMeasure measure() @system
        => TextMeasure(cast(const(void)*) &this, cast(TextMeasure.AdvanceFn) &advanceThunk,
            cast(TextMeasure.MetricsFn) &metricsThunk);
}

// ── colours ─────────────────────────────────────────────────────────────────

private auto v4of(Rgba c) @safe pure nothrow @nogc
{
    import sparkles.shaders : v4;
    return v4(((c >> 24) & 0xFF) / 255.0f, ((c >> 16) & 0xFF) / 255.0f, ((c >> 8) & 0xFF) / 255.0f,
        (c & 0xFF) / 255.0f);
}

private auto rgbOf(Rgba c) @safe pure nothrow @nogc
{
    import sparkles.base.term_color : RgbColor;
    return RgbColor(cast(ubyte) (c >> 24), cast(ubyte) (c >> 16), cast(ubyte) (c >> 8));
}

private enum Rgba pageBg = 0x1b1d26ff, outsideBg = 0x101116ff;

// ── the viewer ──────────────────────────────────────────────────────────────

/// What the inspector found under the pointer.
private struct Hit
{
    bool found;
    SceneOp tag;
}

/// One expected rectangle of a golden.
private struct Expect
{
    string path;
    bool hasX, hasY, hasW, hasH;
    int x, y, w, h;
}

struct Viewer(P)
{
    P proto;
    private size_t page;
    private Unit unit;
    private bool unitForced;
    private int fixedW, fixedH;
    // the clock
    private double speed = 1;
    private bool paused, stepOnce;
    private int clockStep;
    private double clockMs = 0;
    private MonoTime lastFrame;
    private uint frameNo;
    // the sweep
    private int[] sweep;
    private size_t sweepAt;
    private int[] shotWidths, shotsTaken;
    private bool sweepEnding;
    private int cellW_ = 1, cellH_ = 1;
    private int[2][2] scripted;   // --pointer, --click
    private bool[2] hasScripted;
    private string shotDir;
    // what the user sees
    private bool inspect, hud = true;
    private int pointerX = -1, pointerY = -1; // window px (GUI) or cells (TUI)
    private Event[] pending;
    private Scene scene;
    private FrameReport report;
    private double frameMs, avgLayoutMs;
    private File dumpFile;
    private Expect[] golden;
    private string goldenPage;
    private int goldenMismatches;
    private bool animating;
    // the agreement check: drawn text against the box it was laid out in
    private double maxOvershoot;
    private ulong textRuns;
    string failure;

    string pageName() const => P.pages[page].name;

    /// The window's title: the prototype and the page shown.
    string windowTitle() const => format("%s · %s", P.name, pageName);

    /// Applies the command line; an error message, or null.
    string configure(in ViewerCli o)
    {
        import std.algorithm : map, splitter;
        import std.array : array;
        import std.conv : ConvException, to;

        const want = o.page.length ? o.page : P.pages[0].name;
        bool found;
        foreach (i, p; P.pages)
            if (p.name == want)
            {
                page = i;
                found = true;
            }
        if (!found)
            return format("no page %s in %s (--list-pages)", want, P.name);
        if (o.unit.length)
        {
            if (o.unit != "px" && o.unit != "cells")
                return "--unit is px or cells";
            unit = o.unit == "px" ? Unit.px : Unit.cells;
            unitForced = true;
        }
        fixedW = o.width;
        fixedH = o.height;
        speed = o.speed;
        paused = o.paused;
        clockStep = o.clockStep;
        inspect = o.inspect;
        hud = !o.noHud;
        try
        {
            if (o.sweep.length)
            {
                const parts = o.sweep.splitter(':').map!(to!int).array;
                if (parts.length != 3 || parts[2] <= 0 || parts[1] < parts[0])
                    return "--sweep is FROM:TO:STEP, FROM <= TO, STEP > 0";
                for (int w = parts[0]; w <= parts[1]; w += parts[2])
                    sweep ~= w;
                if (sweep[$ - 1] != parts[1])
                    sweep ~= parts[1];
            }
            if (o.shotAt.length)
                shotWidths = o.shotAt.splitter(',').map!(to!int).array;
        }
        catch (ConvException)
            return "--sweep and --shot-at take integers";
        if (shotWidths.length && !sweep.length)
            return "--shot-at needs --sweep";
        shotDir = o.shotDir;
        foreach (i, spec; [o.pointer, o.click])
            if (spec.length)
            {
                const xy = spec.splitter(',').map!(to!int).array;
                if (xy.length != 2)
                    return "--pointer and --click take X,Y";
                scripted[i] = [xy[0], xy[1]];
                hasScripted[i] = true;
            }
        if (o.dump.length)
            dumpFile = File(o.dump, "w");
        if (o.golden.length)
            if (const why = loadGolden(o.golden))
                return why;
        openPage();
        return null;
    }

    private void openPage()
    {
        cast(void) proto.open(P.pages[page].name);
        if (!unitForced)
            unit = P.pages[page].units[0];
        clockMs = 0;
        frameNo = 0;
        lastFrame = MonoTime.init;
    }

    private string loadGolden(string path)
    {
        import std.file : readText;
        import std.json : JSONException, JSONType, parseJSON;

        try
        {
            const j = parseJSON(readText(path));
            if (j["schema"].str != "proto-viewer.golden/1")
                return path ~ ": schema is not proto-viewer.golden/1";
            goldenPage = j["page"].str;
            if ("unit" in j && !unitForced)
            {
                unit = j["unit"].str == "px" ? Unit.px : Unit.cells;
                unitForced = true;
            }
            if ("surface" in j)
            {
                fixedW = cast(int) j["surface"]["w"].integer;
                fixedH = cast(int) j["surface"]["h"].integer;
            }
            foreach (n; j["nodes"].array)
            {
                Expect e;
                e.path = n["path"].str;
                if ("x" in n) { e.hasX = true; e.x = cast(int) n["x"].integer; }
                if ("y" in n) { e.hasY = true; e.y = cast(int) n["y"].integer; }
                if ("w" in n) { e.hasW = true; e.w = cast(int) n["w"].integer; }
                if ("h" in n) { e.hasH = true; e.h = cast(int) n["h"].integer; }
                golden ~= e;
            }
            foreach (i, p; P.pages)
                if (p.name == goldenPage)
                    page = i;
        }
        catch (JSONException e)
            return path ~ ": " ~ e.msg;
        catch (Exception e)
            return path ~ ": " ~ e.msg;
        return null;
    }

    void finish()
    {
        if (dumpFile.isOpen)
            dumpFile.close();
        if (textRuns)
            stderr.writefln("proto-viewer: %s text runs drawn; the widest overshot its box by %.2f px",
                textRuns, maxOvershoot);
        if (golden.length)
            stderr.writefln("proto-viewer: golden: %s of %s rects mismatched", goldenMismatches, golden.length);
    }

    // ── input ───────────────────────────────────────────────────────────────

    void handle(H)(ref H h, in Event e)
    {
        import std.sumtype : match;

        bool mine;
        e.match!(
            (KeyEvent k) {
                mine = true;
                switch (k.key)
                {
                    case Key.f2: inspect = !inspect; break;
                    case Key.f3: hud = !hud; break;
                    case Key.f4:
                        unit = unit == Unit.px ? Unit.cells : Unit.px;
                        unitForced = true;
                        openPage();
                        break;
                    case Key.f5, Key.pageUp:
                        page = (page + P.pages.length - 1) % P.pages.length;
                        openPage();
                        retitle(h);
                        break;
                    case Key.f6, Key.pageDown:
                        page = (page + 1) % P.pages.length;
                        openPage();
                        retitle(h);
                        break;
                    case Key.f7: paused = !paused; break;
                    case Key.f8: paused = true; stepOnce = true; break;
                    case Key.f9: speed = speed > 1.0 / 64 ? speed / 2 : speed; break;
                    case Key.f10: speed = speed < 8 ? speed * 2 : speed; break;
                    case Key.char_:
                        if (k.ch == 'q' && k.mods.ctrl)
                            h.quit();
                        else
                            mine = false;
                        break;
                    default: mine = false;
                }
            },
            (PointerEvent p) { pointerX = p.pos.x; pointerY = p.pos.y; },
            (WheelEvent w) { pointerX = w.pos.x; pointerY = w.pos.y; },
            (_) {});
        if (!mine)
            pending ~= e;
        h.requestFrame();
    }

    // The page changed: the window's title follows (it was set once, at start).
    private void retitle(H)(ref H h)
    {
        static if (__traits(hasMember, H, "title"))
            h.title(windowTitle);
    }

    void present(H)(ref H h)
    {
        if (animating || sweep.length || !paused || stepOnce)
            h.requestFrame();
    }

    // ── the frame ───────────────────────────────────────────────────────────

    private enum bool pixelCanvas(C) = __traits(compiles, (C* c) { c.fillPx(0, 0, 1, 1, v4of(0)); });

    void draw(H)(ref H h)
    {
        static if (is(typeof(h.canvas()) == C*, C))
            auto canvas = h.canvas();
        else
        {
            auto canvasValue = h.canvas();
            auto canvas = &canvasValue;
        }
        alias Canvas = typeof(*canvas);
        enum gui = pixelCanvas!Canvas;

        // the window, and the surface laid out in it
        static if (gui)
        {
            const winW = h.pixels.width, winH = h.pixels.height;
            const cw = h.cellWidth, ch = h.cellHeight;
            cellW_ = cw;
            cellH_ = ch;
        }
        else
        {
            const winW = h.size.width, winH = h.size.height;
            enum cw = 1, ch = 1;
            unit = Unit.cells; // a terminal shows cells
        }
        const toUnitX = unit == Unit.px ? 1 : cw, toUnitY = unit == Unit.px ? 1 : ch;
        Surface s;
        s.unit = unit;
        s.cellW = cw;
        s.cellH = ch;
        s.w = fixedW > 0 ? fixedW : winW / toUnitX;
        s.h = fixedH > 0 ? fixedH : winH / toUnitY;
        if (sweep.length)
            s.w = sweep[sweepAt];

        // the clock
        const now = MonoTime.currTime;
        const realMs = lastFrame == MonoTime.init ? 0.0 : (now - lastFrame).total!"usecs" / 1000.0;
        lastFrame = now;
        const advance = clockStep > 0 ? clockStep : realMs * speed;
        int deltaMs;
        if (!paused || stepOnce)
        {
            const before = cast(int) clockMs;
            clockMs += stepOnce ? 16 : advance;
            deltaMs = cast(int) clockMs - before;
            stepOnce = false;
        }
        const clock = Clock(cast(int) clockMs, deltaMs, frameNo);

        // the scripted pointer: a move on frame 1, a click on frame 2
        {
            import sparkles.input : Point, PointerAction, PointerButton;
            if (frameNo == 1 && hasScripted[0])
            {
                pointerX = scripted[0][0];
                pointerY = scripted[0][1];
                pending ~= Event(PointerEvent(action: PointerAction.move, pos: Point(pointerX, pointerY)));
            }
            if (frameNo == 2 && hasScripted[1])
                foreach (a; [PointerAction.press, PointerAction.release])
                    pending ~= Event(PointerEvent(action: a, button: PointerButton.left,
                        pos: Point(scripted[1][0], scripted[1][1])));
        }
        // events into surface units
        foreach (ref e; pending)
            e = toSurface(e, toUnitX, toUnitY);

        static if (gui)
        {
            auto cm = CanvasMeasure!Canvas(canvas);
            const tm = unit == Unit.px ? cm.measure() : TextMeasure.init;
        }
        else
            const tm = TextMeasure.init;

        static if (__traits(hasMember, P, "inspecting"))
            proto.inspecting = inspect;
        scene.clear();
        const t0 = MonoTime.currTime;
        {
            auto zone = cpuZone!"prototype";
            report = proto.frame(s, pending, clock, tm, scene);
        }
        pending.length = 0;
        frameMs = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
        const lay = report.layoutNs / 1e6;
        avgLayoutMs = frameNo == 0 ? lay : avgLayoutMs * 0.9 + lay * 0.1;
        animating = report.animating;

        // the page, the area outside the surface, the scene
        fill(canvas, 0, 0, winW, winH, outsideBg, cw, ch, true);
        const page = pageArea(s.w * toUnitX, fixedW > 0 || sweep.length, winW,
            s.h * toUnitY, fixedH > 0, winH);
        fill(canvas, 0, 0, page[0], page[1], pageBg, cw, ch, true);
        lowerScene(canvas, tm, toUnitX, toUnitY);
        if (golden.length)
            drawGolden(canvas, toUnitX, toUnitY);
        if (inspect)
            drawInspector(canvas, toUnitX, toUnitY, winW, winH);
        if (hud)
            drawHud(canvas, s, winW, winH);

        if (dumpFile.isOpen)
        {
            static if (__traits(hasMember, P, "dumpLayout"))
            {
                dumpFile.writef(`{"frame":%s,"page":"%s","unit":"%s","surface":{"w":%s,"h":%s},"clock":%s,"nodes":`,
                    frameNo, pageName, unit == Unit.px ? "px" : "cells", s.w, s.h, clock.nowMs);
                proto.dumpLayout((const(char)[] t) { dumpFile.write(t); });
                dumpFile.writeln("}");
            }
        }

        // the sweep: one width a frame; a shot where asked
        if (sweep.length)
        {
            static if (__traits(hasMember, H, "screenshot"))
            {
                import std.algorithm : canFind;
                import std.file : mkdirRecurse;
                import std.path : buildPath;

                if (shotWidths.canFind(s.w) && !shotsTaken.canFind(s.w))
                {
                    shotsTaken ~= s.w;
                    mkdirRecurse(shotDir);
                    const path = buildPath(shotDir, format("%s-%s-%s.png", pageName,
                        unit == Unit.px ? "px" : "cells", s.w));
                    h.screenshot(path);
                    // the surface's part of the window, for a script that crops the shot
                    stderr.writefln("shot: %s %sx%s", path, s.w * toUnitX, s.h * toUnitY);
                }
            }
            // after the last width, one frame more, so its shot is written
            if (sweepAt + 1 < sweep.length)
                sweepAt++;
            else if (!sweepEnding)
                sweepEnding = true;
            else
                h.quit();
        }
        frameNo++;
    }

    private static Event toSurface(Event e, int ux, int uy)
    {
        import std.sumtype : match;

        return e.match!(
            (PointerEvent p) { p.pos.x /= ux; p.pos.y /= uy; return Event(p); },
            (WheelEvent w) { w.pos.x /= ux; w.pos.y /= uy; return Event(w); },
            (_) => e);
    }

    // ── lowering the scene ──────────────────────────────────────────────────

    // Clips, in device units, intersected as they nest.
    private int[4][] clips;

    private void fill(C)(C* c, int x, int y, int w, int h, Rgba colour, int cw, int ch, bool device = false)
    {
        if (w <= 0 || h <= 0 || (colour & 0xFF) == 0)
            return;
        static if (pixelCanvas!C)
            c.fillPx(x, y, w, h, v4of(colour));
        else
        {
            import sparkles.ui.geometry : Rect;
            import sparkles.ui.style : Visual;
            c.fillRect(Rect(x, y, w, h), Visual(bg: rgbOf(colour), hasBg: true));
        }
    }

    private void applyClip(C)(C* c)
    {
        static if (pixelCanvas!C)
        {
            if (clips.length)
                c.clipPx(clips[$ - 1][0], clips[$ - 1][1], clips[$ - 1][2], clips[$ - 1][3]);
            else
                c.unclipPx();
        }
        else static if (__traits(compiles, c.popClip()))
        {
            // the grid canvas clips by its own stack (pushed in lowerScene)
        }
    }

    private void lowerScene(C)(C* c, in TextMeasure tm, int ux, int uy)
    {
        import sparkles.ui.geometry : Point, Rect;
        import sparkles.ui.style : Visual;

        enum gui = pixelCanvas!C;
        clips.length = 0;
        foreach (ref op; scene.ops)
        {
            final switch (op.op)
            {
                case OpCode.fill:
                    fill(c, op.x * ux, op.y * uy, op.w * ux, op.h * uy, op.rgba, ux, uy);
                    break;
                case OpCode.stroke:
                    static if (gui)
                    {
                        const x = op.x * ux, y = op.y * uy, w = op.w * ux, h = op.h * uy;
                        const t = ux == 1 ? op.width : 1;
                        if (ux == 1)
                        {
                            fill(c, x, y, w, t, op.rgba, 1, 1);
                            fill(c, x, y + h - t, w, t, op.rgba, 1, 1);
                            fill(c, x, y + t, t, h - 2 * t, op.rgba, 1, 1);
                            fill(c, x + w - t, y + t, t, h - 2 * t, op.rgba, 1, 1);
                        }
                        else // a cell frame: a line through the cells' middles
                        {
                            const mx = ux / 2, my = uy / 2;
                            fill(c, x + mx, y + my, w - ux + 1, 1, op.rgba, 1, 1);
                            fill(c, x + mx, y + h - uy + my, w - ux + 1, 1, op.rgba, 1, 1);
                            fill(c, x + mx, y + my, 1, h - uy + 1, op.rgba, 1, 1);
                            fill(c, x + w - ux + mx, y + my, 1, h - uy + 1, op.rgba, 1, 1);
                        }
                    }
                    else
                        cellFrame(c, op.x, op.y, op.w, op.h, op.rgba);
                    break;
                case OpCode.line:
                    drawLine(c, op.x * ux + ux / 2, op.y * uy + uy / 2, op.w * ux + ux / 2, op.h * uy + uy / 2,
                        op.rgba, op.width);
                    break;
                case OpCode.text:
                    static if (gui)
                    {
                        if (ux == 1 && tm.isSet)
                            drawRun(c, tm, op);
                        else
                            c.labelPx(op.text, op.x * ux, op.y * uy, v4of(op.rgba));
                    }
                    else
                        c.textRun(Point(op.x, op.y), op.text, Visual(fg: rgbOf(op.rgba)));
                    break;
                case OpCode.pushClip:
                    {
                        int[4] r = [op.x * ux, op.y * uy, op.w * ux, op.h * uy];
                        if (clips.length)
                            r = intersect(r, clips[$ - 1]);
                        clips ~= r;
                        static if (gui)
                            applyClip(c);
                        else static if (__traits(compiles, c.pushClip(Rect(0, 0, 1, 1))))
                            c.pushClip(Rect(r[0], r[1], r[2], r[3]));
                    }
                    break;
                case OpCode.popClip:
                    if (clips.length)
                        clips.length--;
                    static if (gui)
                        applyClip(c);
                    else static if (__traits(compiles, c.popClip()))
                        c.popClip();
                    break;
                case OpCode.tag, OpCode.guide:
                    break;
            }
        }
        while (clips.length)
        {
            clips.length--;
            static if (!gui && __traits(compiles, c.popClip()))
                c.popClip();
        }
        static if (gui)
            c.unclipPx();
    }

    private static int[4] intersect(int[4] a, int[4] b) @safe pure nothrow @nogc
    {
        const x0 = a[0] > b[0] ? a[0] : b[0], y0 = a[1] > b[1] ? a[1] : b[1];
        const x1 = a[0] + a[2] < b[0] + b[2] ? a[0] + a[2] : b[0] + b[2];
        const y1 = a[1] + a[3] < b[1] + b[3] ? a[1] + a[3] : b[1] + b[3];
        return [x0, y0, x1 > x0 ? x1 - x0 : 0, y1 > y0 ? y1 - y0 : 0];
    }

    // One line of proportional text: each word at the pen position the
    // prototype measured it at, its baseline where the prototype put it.
    private void drawRun(C)(C* c, in TextMeasure tm, in SceneOp op)
    {
        const d = drawTextOp(c, tm, op);
        if (d.right < 0)
            return;
        // the agreement: what was drawn against what layout measured for this line
        const over = d.right - d.measured;
        textRuns++;
        if (over > maxOvershoot || textRuns == 1)
            maxOvershoot = over;
    }

    private void drawLine(C)(C* c, int x0, int y0, int x1, int y1, Rgba colour, int width)
    {
        static if (pixelCanvas!C)
        {
            import std.math : abs;
            const dx = x1 - x0, dy = y1 - y0;
            if (dy == 0 || dx == 0)
                return fill(c, dx < 0 ? x1 : x0, dy < 0 ? y1 : y0, abs(dx) + width, abs(dy) + width, colour, 1, 1);
            const n = abs(dx) > abs(dy) ? abs(dx) : abs(dy);
            foreach (i; 0 .. n + 1)
                fill(c, x0 + dx * i / n, y0 + dy * i / n, width, width, colour, 1, 1);
        }
        else
        {
            import sparkles.ui.geometry : Point;
            import sparkles.ui.style : Visual;
            import std.math : abs;
            const dx = x1 - x0, dy = y1 - y0;
            const n = abs(dx) > abs(dy) ? abs(dx) : abs(dy);
            foreach (i; 0 .. n + 1)
                c.glyph(Point(x0 + (n ? dx * i / n : 0), y0 + (n ? dy * i / n : 0)),
                    dy == 0 ? '─' : dx == 0 ? '│' : '·', Visual(fg: rgbOf(colour)));
        }
    }

    private void cellFrame(C)(C* c, int x, int y, int w, int h, Rgba colour)
    {
        import sparkles.ui.geometry : Point;
        import sparkles.ui.style : Visual;
        if (w < 2 || h < 2)
            return;
        const v = Visual(fg: rgbOf(colour));
        foreach (i; 1 .. w - 1)
        {
            c.glyph(Point(x + i, y), '─', v);
            c.glyph(Point(x + i, y + h - 1), '─', v);
        }
        foreach (j; 1 .. h - 1)
        {
            c.glyph(Point(x, y + j), '│', v);
            c.glyph(Point(x + w - 1, y + j), '│', v);
        }
        c.glyph(Point(x, y), '┌', v);
        c.glyph(Point(x + w - 1, y), '┐', v);
        c.glyph(Point(x, y + h - 1), '└', v);
        c.glyph(Point(x + w - 1, y + h - 1), '┘', v);
    }

    // ── the inspector ───────────────────────────────────────────────────────

    private void outline(C)(C* c, int x, int y, int w, int h, Rgba colour)
    {
        static if (pixelCanvas!C)
            c.outlinePx(x, y, w, h, v4of(colour));
        else
            cellFrame(c, x, y, w, h, colour);
    }

    private void drawInspector(C)(C* c, int ux, int uy, int winW, int winH)
    {
        enum gui = pixelCanvas!C;
        Hit hit;
        const px = pointerX / (gui ? ux : 1), py = pointerY / (gui ? uy : 1);
        foreach (ref op; scene.ops)
        {
            if (op.op == OpCode.tag)
            {
                static if (gui)
                {
                    // padding tinted green, the border box outlined
                    const b = op, n = op.content;
                    fill(c, b.x * ux, b.y * uy, b.w * ux, (n.y - b.y) * uy, 0x4caf5040, ux, uy);
                    fill(c, b.x * ux, (n.y + n.h) * uy, b.w * ux, (b.y + b.h - n.y - n.h) * uy, 0x4caf5040, ux, uy);
                    fill(c, b.x * ux, n.y * uy, (n.x - b.x) * ux, n.h * uy, 0x4caf5040, ux, uy);
                    fill(c, (n.x + n.w) * ux, n.y * uy, (b.x + b.w - n.x - n.w) * ux, n.h * uy, 0x4caf5040, ux, uy);
                    outline(c, b.x * ux, b.y * uy, b.w * ux, b.h * uy, 0x82aaff70);
                }
                if (px >= op.x && py >= op.y && px < op.x + op.w && py < op.y + op.h)
                    hit = Hit(true, op); // pre-order: the last one containing the pointer is the deepest
            }
            else if (op.op == OpCode.guide)
            {
                static if (gui)
                {
                    const colour = op.guide == GuideKind.baseline ? 0xff6e6e90 : 0xffcc00a0;
                    if (op.guide == GuideKind.gap)
                        fill(c, op.x * ux, op.y * uy, op.w * ux, op.h * uy, 0xc678dd40, ux, uy);
                    else
                        drawLine(c, op.x * ux, op.y * uy, op.w * ux, op.h * uy, colour, 1);
                }
            }
        }
        if (!hit.found || pointerX < 0)
            return;
        const t = hit.tag;
        outline(c, t.x * ux, t.y * uy, t.w * ux, t.h * uy, 0xffcc00ff);
        static if (gui)
            outline(c, t.content.x * ux, t.content.y * uy, t.content.w * ux, t.content.h * uy, 0x4caf50ff);
        string[] lines;
        static if (__traits(hasMember, P, "describe"))
            proto.describe(t.node, (const(char)[] l) { lines ~= l.idup; });
        else
            lines ~= format("#%s %s,%s %sx%s", t.node, t.x, t.y, t.w, t.h);
        card(c, lines, pointerX + (gui ? 16 : 2), pointerY + (gui ? 16 : 1), winW, winH);
    }

    // A box of cell-font lines at window position (x, y), kept on screen.
    private void card(C)(C* c, const(string)[] lines, int x, int y, int winW, int winH)
    {
        import sparkles.ui.geometry : Point;
        import sparkles.ui.style : Visual;

        size_t widest;
        foreach (l; lines)
            if (codePoints(l) > widest)
                widest = codePoints(l);
        static if (pixelCanvas!C)
        {
            const cw = cellW_, ch = cellH_;
            const w = cast(int) (widest + 2) * cw, h = cast(int) (lines.length + 1) * ch;
            x = placeCard(x, w, winW);
            y = placeCard(y, h, winH);
            fill(c, x, y, w, h, 0x0b0c10e8, 1, 1);
            c.outlinePx(x, y, w, h, v4of(0xffcc00ff));
            foreach (i, l; lines)
                c.labelPx(l, x + cw, y + ch / 2 + cast(int) i * ch, v4of(i ? 0xd8dae5ff : 0xffcc00ff));
        }
        else
        {
            const w = cast(int) widest + 2, h = cast(int) lines.length;
            x = placeCard(x, w, winW);
            y = placeCard(y, h, winH);
            fill(c, x, y, w, h, 0x0b0c10ff, 1, 1);
            foreach (i, l; lines)
                c.textRun(Point(x + 1, y + cast(int) i), l, Visual(fg: rgbOf(0xffcc00ff), bg: rgbOf(0x0b0c10ff),
                    hasBg: true));
        }
    }

    /// The HUD's lines: short ones (at most 56 code points), so the card fits
    /// a window of 60 cells whole and a narrower one shows each line's start.
    string[] hudLines(in Surface s) const
    {
        return [
            format("%s · %s  (%s/%s)  %s %s×%s", P.name, pageName, page + 1, P.pages.length,
                s.unit == Unit.px ? "px" : "cells", s.w, s.h),
            format("frame %s  proto %.2f ms  %s nodes", frameNo, frameMs, report.nodes),
            format("build %.3f  layout %.3f (avg %.3f)  paint %.3f ms", report.buildNs / 1e6,
                report.layoutNs / 1e6, avgLayoutMs, report.paintNs / 1e6),
            format("clock %s ms  %s%s", cast(int) clockMs, paused ? "paused" : format("×%g", speed),
                golden.length ? format("  golden: %s/%s mismatched", goldenMismatches, golden.length) : ""),
            "F2 inspect  F3 hud  F4 px/cells  F5/F6 page",
            "F7 pause  F8 step  F9/F10 speed  Ctrl-Q quit",
        ];
    }

    // The HUD in the window's bottom-right corner: `card` moves it in from the
    // corner by its own size. (It was asked for 96 cells in from the right,
    // which put it off the window's left edge in a narrower window.)
    private void drawHud(C)(C* c, in Surface s, int winW, int winH)
        => card(c, hudLines(s), winW, winH, winW, winH);

    // ── the golden overlay ──────────────────────────────────────────────────

    private void drawGolden(C)(C* c, int ux, int uy)
    {
        static if (__traits(hasMember, P, "nodeAt"))
        {
            goldenMismatches = 0;
            if (goldenPage != pageName)
                return;
            foreach (ref e; golden)
            {
                const n = proto.nodeAt(e.path);
                if (n == uint.max)
                {
                    goldenMismatches++;
                    continue;
                }
                const got = proto.rectOf(n), parent = proto.parentRect(n);
                // expected: relative to the parent, as the golden schema says
                const ex = parent.x + (e.hasX ? e.x : got.x - parent.x), ey = parent.y + (e.hasY ? e.y : got.y - parent.y);
                const ew = e.hasW ? e.w : got.w, eh = e.hasH ? e.h : got.h;
                const bad = ex != got.x || ey != got.y || ew != got.w || eh != got.h;
                if (bad)
                {
                    goldenMismatches++;
                    fill(c, got.x * ux, got.y * uy, got.w * ux, got.h * uy, 0xff303050, ux, uy);
                }
                outline(c, ex * ux, ey * uy, ew * ux, eh * uy, bad ? 0xff3030ff : 0x30ff60ff);
            }
        }
    }
}

/**
The page's background, `[w, h]` in device units, for a surface `surfaceW` ×
`surfaceH` in a window `winW` × `winH`. A side the window sets (no `--width`,
`--height` or `--sweep` fixing it) is the window's: a cell surface is the
window's whole cells, and the part of a cell left over at its right and
bottom is page too, not "outside" (it showed as a dark strip at the edge of
any window that is not a whole number of cells). A side fixed smaller than
the window leaves the rest outside, as it should be seen.
*/
int[2] pageArea(int surfaceW, bool fixedW, int winW, int surfaceH, bool fixedH, int winH) @safe pure nothrow @nogc
    => [fixedW ? surfaceW : winW, fixedH ? surfaceH : winH];

///
@("viewer.pageArea")
@safe pure nothrow @nogc unittest
{
    // a 670 x 435 px window in 11 x 24 px cells: 60 x 18 cells, 10 and 3 px over
    assert(pageArea(60 * 11, false, 670, 18 * 24, false, 435) == [670, 435]);
    // --width 40: the rest of the width is outside the surface
    assert(pageArea(40 * 11, true, 670, 18 * 24, false, 435) == [440, 435]);
    assert(pageArea(660, false, 670, 300, true, 435) == [670, 300]);
}

/**
Where a card of `size` goes along one axis of a window `win` long, asked for
at `at`: moved back as far as it must to end inside the window, but never
before its start. A card longer than the window starts at 0, so what is cut
off is its end, not its beginning.
*/
int placeCard(int at, int size, int win) @safe pure nothrow @nogc
{
    if (at + size > win)
        at = win - size;
    return at < 0 ? 0 : at;
}

///
@("viewer.placeCard")
@safe pure nothrow @nogc unittest
{
    assert(placeCard(10, 20, 100) == 10);   // fits where asked
    assert(placeCard(100, 20, 100) == 80);  // past the end: flush with it
    assert(placeCard(-5, 20, 100) == 0);    // before the start
    assert(placeCard(100, 120, 100) == 0);  // longer than the window: its start shows
}

// ── text, drawn as it was measured ──────────────────────────────────────────

/// Where a text op's drawing ended (`right`, -1 when nothing was drawn) and
/// where layout measured it to end, in device pixels.
struct DrawnText
{
    double right = -1, measured = 0;
}

/**
Draws one line of proportional text (`OpCode.text` at a pixel `size64`):
each word at the pen position `tm` measured it at, through the interface face
at that exact em (`interfaceSizeStep`), its baseline where the prototype put
it. What layout measured and what is drawn come from the same shaping.
*/
DrawnText drawTextOp(C)(C* c, in TextMeasure tm, in SceneOp op)
{
    const step = c.interfaceSizeStep(op.size64);
    if (step < 0)
    {
        c.labelPx(op.text, op.x, op.y, v4of(op.rgba));
        return DrawnText.init;
    }
    const st = c.interfaceStep(step);
    const top = op.y + round64(op.baseline64) - st.ascent;
    const colour = v4of(op.rgba);
    DrawnText d;
    d.right = op.x;
    eachWord(tm, op.text, op.size64, (scope const(char)[] word, int pen64) @trusted {
        const x = op.x + round64(pen64);
        const drawn = c.interfaceTextPx(word, step, false, x, top, colour);
        if (drawn >= 0 && x + drawn > d.right)
            d.right = x + drawn;
    });
    d.measured = op.x + lineWidth64(tm, op.text, op.size64) / 64.0;
    return d;
}
