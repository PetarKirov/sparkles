/**
The model of the Variable Typographic ASCII page (pretext
`pages/demos/variable-typographic-ascii.ts`): the glyph palette — every
charset glyph in three weights and two slants, with its measured width and
its ink — the brightness-to-glyph lookup, and the particle simulation that
drives the source canvas and the brightness field.

Everything here is pixel arithmetic over plain arrays: the page measures
widths with `sparkles:text-layout`, rasterizes ink with `sparkles:font`
(`glyphBrightness`), and draws.

The simulation runs in pretext's units — one step per 60 fps frame — but
steps are driven by elapsed time (`Simulation.advance`) and its jitter comes
from a seeded generator, so a run is reproducible.
*/
module pages.ascii_model;

import std.algorithm : max, min, sort, SwapStrategy;
import std.math : ceil, cos, floor, PI, sin, sqrt;

import sparkles.font : Instance, OutlinePoint, OutlineSegment, Ppem, RasterRegion, RasterWorkspace,
    prepareRaster;

/// Pretext's layout constants (`variable-typographic-ascii.ts:3-24`).
enum cols = 50, rows = 28;
/// ditto
enum fontSize = 14, lineHeight = 16, targetRowW = 440, artPadding = 14;
/// ditto
enum fieldOversample = 2, fieldCols = cols * fieldOversample, fieldRows = rows * fieldOversample;
/// ditto: `round(220 · 28·16 / 440)`.
enum canvasW = 220, canvasH = 224;
/// ditto
enum particleCount = 120, spriteR = 14, attractorR = 12, largeAttractorR = 30;
/// ditto
enum double attractorForce1 = 0.22, attractorForce2 = 0.05, fieldDecay = 0.82;
/// ditto
enum double fieldScaleX = fieldCols / cast(double) canvasW, fieldScaleY = fieldRows / cast(double) canvasH;
/// The width a proportional glyph aims at: a 440 px row over 50 columns.
enum double targetCellW = targetRowW / cast(double) cols;

/// The glyphs the proportional panel picks from (space included, never measured).
immutable string charset = " .,:;!+-=*#@%&abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
/// The weights, in palette order; the slant is the outer loop (normal, then italic).
immutable int[3] weights = [300, 500, 800];
/// The monospace panel's ramp, darkest first.
immutable string monoRamp = " .`-_:,;^=+/|)\\!?0oOQ#%@";

/// Variant `v`'s weight and slant (`v = italic · 3 + weight index`).
int variantWeight(ubyte v) @safe pure nothrow @nogc => weights[v % 3];
/// ditto
bool variantItalic(ubyte v) @safe pure nothrow @nogc => v >= 3;

/// One glyph of the palette.
struct PaletteEntry
{
    char ch;
    ubyte variant;
    /// Its advance at 14 px.
    double width;
    /// Its ink: raw, then normalized to the palette's brightest.
    double brightness;
}

///
@("ascii_model.variant.layout")
@safe pure nothrow @nogc unittest
{
    assert(variantWeight(0) == 300 && !variantItalic(0));
    assert(variantWeight(5) == 800 && variantItalic(5));
}

/**
Normalizes brightness to the brightest entry and sorts by it, stably (as
JavaScript's sort is): `variable-typographic-ascii.ts:104-111`.
*/
void normalizePalette(PaletteEntry[] palette) @safe pure
{
    double top = 0;
    foreach (ref e; palette)
        top = max(top, e.brightness);
    if (top > 0)
        foreach (ref e; palette)
            e.brightness /= top;
    palette.sort!((a, b) => a.brightness < b.brightness, SwapStrategy.stable);
}

///
@("ascii_model.normalizePalette.scalesAndSorts")
@safe pure unittest
{
    auto p = [PaletteEntry('a', 0, 8, 0.4), PaletteEntry('b', 0, 8, 0.1), PaletteEntry('c', 0, 8, 0.2)];
    normalizePalette(p);
    assert(p[0].ch == 'b' && p[2].ch == 'a');
    assert(p[2].brightness == 1 && p[0].brightness == 0.25);
}

/**
The palette index best matching `target`: binary search for the first entry
at least that bright, then the best score over 15 entries either side,
brightness error weighted 2.5 against the relative width error from the
cell (`variable-typographic-ascii.ts:115-137`).
*/
size_t findBest(scope const(PaletteEntry)[] palette, double target) @safe pure nothrow @nogc
in (palette.length > 0)
{
    size_t lo = 0, hi = palette.length - 1;
    while (lo < hi)
    {
        const mid = (lo + hi) >> 1;
        if (palette[mid].brightness < target)
            lo = mid + 1;
        else
            hi = mid;
    }
    double bestScore = double.infinity;
    size_t best = lo;
    const start = lo >= 15 ? lo - 15 : 0, end = min(palette.length, lo + 15);
    foreach (i; start .. end)
    {
        const e = palette[i];
        const d = e.brightness - target, w = e.width - targetCellW;
        const score = (d < 0 ? -d : d) * 2.5 + (w < 0 ? -w : w) / targetCellW;
        if (score < bestScore)
        {
            bestScore = score;
            best = i;
        }
    }
    return best;
}

/// Width breaks a tie in brightness: the glyph nearer the 8.8 px cell wins.
@("ascii_model.findBest.prefersCellWidth")
@safe pure nothrow @nogc unittest
{
    immutable PaletteEntry[3] p = [
        PaletteEntry('i', 0, 3.5, 0.5), PaletteEntry('n', 0, 8.6, 0.5), PaletteEntry('W', 0, 14, 0.5)
    ];
    assert(findBest(p[], 0.5) == 1);
    immutable PaletteEntry[3] q = [
        PaletteEntry('.', 0, 8.8, 0.1), PaletteEntry('o', 0, 8.8, 0.5), PaletteEntry('@', 0, 8.8, 0.9)
    ];
    assert(findBest(q[], 0.85) == 2 && findBest(q[], 0) == 0 && findBest(q[], 0.45) == 1);
}

/// One brightness level's glyphs, for both panels.
struct Cell
{
    /// The monospace glyph.
    char mono = ' ';
    /// The proportional glyph; `' '` draws nothing and advances a space.
    char prop = ' ';
    /// Its variant and alpha class (1–10, tenths of the gold).
    ubyte variant, alpha;
    /// Its advance.
    float width = 0;
}

/**
The 256-level lookup (`variable-typographic-ascii.ts:140-158`): levels
under 0.03 are a space `spaceWidth` wide; above, `findBest` picks the
glyph and `round(b · 10)` its alpha class. The monospace ramp is indexed
by `floor(b · ramp length)`.
*/
Cell[256] buildLookup(scope const(PaletteEntry)[] palette, float spaceWidth) @safe pure nothrow @nogc
{
    Cell[256] lut;
    foreach (i; 0 .. 256)
    {
        const b = i / 255.0;
        auto c = &lut[i];
        c.mono = monoRamp[min(monoRamp.length - 1, cast(size_t) (b * monoRamp.length))];
        if (b < 0.03)
        {
            c.width = spaceWidth;
            continue;
        }
        const e = palette[findBest(palette, b)];
        c.prop = e.ch;
        c.variant = e.variant;
        c.width = cast(float) e.width;
        c.alpha = cast(ubyte) max(1, min(10, cast(int) floor(b * 10 + 0.5)));
    }
    return lut;
}

///
@("ascii_model.buildLookup.levels")
@safe pure nothrow @nogc unittest
{
    immutable PaletteEntry[2] p = [PaletteEntry('.', 1, 4, 0.1), PaletteEntry('@', 4, 12, 1)];
    const lut = buildLookup(p[], 3.5f);
    assert(lut[0].prop == ' ' && lut[0].width == 3.5f && lut[0].mono == ' ');
    assert(lut[7].prop == ' ');         // 7/255 < 0.03
    assert(lut[30].prop == '.' && lut[30].alpha == 1 && lut[30].variant == 1);
    assert(lut[255].prop == '@' && lut[255].alpha == 10 && lut[255].mono == '@');
    assert(lut[128].mono == monoRamp[12]);
}

/**
Scratch for `glyphBrightness`: the rasterizer's caller-owned arrays and a
coverage region, grown on demand.
*/
struct InkScratch
{
    OutlineSegment[] segments;
    OutlinePoint[] points;
    bool[] onCurve;
    ushort[] contourEnds;
    float[] accumulation;
    ubyte[] supersample;
    uint[] pointNumbers;
    int[] deltaX, deltaY;
    int[2][] referenced;
    ubyte[] coverage;

    private RasterWorkspace workspace() return @safe pure nothrow
    {
        if (!points.length)
        {
            enum n = 2048;
            segments.length = 2 * n;
            points.length = n;
            onCurve.length = n;
            contourEnds.length = n / 4;
            pointNumbers.length = n;
            deltaX.length = n;
            deltaY.length = n;
            referenced.length = n;
        }
        return RasterWorkspace(segments, points, onCurve, contourEnds, accumulation, supersample,
            pointNumbers, deltaX, deltaY, referenced);
    }
}

/**
The ink of glyph `gid` of `inst` as pretext estimates it: the glyph drawn
white on a 28 × 28 canvas, its mean alpha (`variable-typographic-ascii.ts:73-85`).
A 14 px glyph at x = 1 on the canvas's middle line lies wholly inside the
canvas, so the mean is the glyph's total coverage over 784 pixels — here
from `sparkles:font`'s own outline rasterizer at the instance's exact
variation coordinates. NaN when the glyph cannot be drawn.
*/
double glyphBrightness(in Instance inst, uint gid, Ppem ppem, ref InkScratch s) @safe pure nothrow
{
    auto ws = s.workspace;
    const prepared = prepareRaster(inst, gid, ppem, ws);
    if (prepared.hasError)
        return double.nan;
    const m = prepared.value.metrics;
    if (m.empty || m.width <= 0 || m.height <= 0)
        return 0;
    if (s.accumulation.length < m.accumulationNeeded)
        s.accumulation.length = m.accumulationNeeded;
    if (s.supersample.length < m.supersampleNeeded)
        s.supersample.length = m.supersampleNeeded;
    const area = size_t(m.width) * m.height;
    if (s.coverage.length < area)
        s.coverage.length = area;
    s.coverage[0 .. area] = 0;
    ws.accumulation = s.accumulation;
    ws.supersample = s.supersample;
    const drawn = prepared.value.rasterize(RasterRegion(s.coverage, m.width, m.width, m.height), ws);
    if (drawn.hasError)
        return double.nan;
    ulong sum;
    foreach (b; s.coverage[0 .. area])
        sum += b;
    return sum / (255.0 * 28 * 28);
}

/// Heavier instances carry more ink: the palette's weight axis is real.
@("ascii_model.glyphBrightness.followsWeight")
@system unittest
{
    import std.file : exists, read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.font : charMap, instance, InstanceSize, openFace, Tag, UserCoordinate;
    import sparkles.test_runner.skip : skipTest;

    const dir = environment.get("SPARKLES_FONTS_PATH", "");
    const path = buildPath(dir, "NotoSans.ttf");
    if (!dir.length || !exists(path))
        skipTest("no NotoSans.ttf under $SPARKLES_FONTS_PATH");
    const bytes = cast(const(ubyte)[]) read(path);
    auto face = openFace(bytes).value;
    const gid = charMap(face).value.glyph('M');
    const ppem = Ppem.fromInteger(fontSize).value;
    InkScratch s;
    double[2] ink;
    foreach (i, w; [300, 800])
    {
        UserCoordinate[1] c = [UserCoordinate(Tag("wght"), w << 16)];
        const inst = instance(face, InstanceSize.pixels(ppem), c[]).value;
        ink[i] = glyphBrightness(inst, gid, ppem, s);
    }
    assert(ink[0] > 0.02 && ink[0] < 0.5, "a 14 px M covers a few percent of 28 × 28");
    assert(ink[1] > ink[0] * 1.3, "800 inks well beyond 300");
    assert(glyphBrightness(instance(face, InstanceSize.pixels(ppem), null).value,
        charMap(face).value.glyph(' '), ppem, s) == 0);
}

/// The sprites' radial falloff: 0.45 at the centre, 0.15 at 0.35, 0 at the rim.
double spriteAlphaAt(double d) @safe pure nothrow @nogc
{
    if (d >= 1)
        return 0;
    if (d <= 0.35)
        return 0.45 + (0.15 - 0.45) * (d / 0.35);
    return 0.15 * (1 - (d - 0.35) / 0.65);
}

///
@("ascii_model.spriteAlphaAt.stops")
@safe pure nothrow @nogc unittest
{
    import std.math : isClose;
    assert(spriteAlphaAt(0) == 0.45 && isClose(spriteAlphaAt(0.35), 0.15) && spriteAlphaAt(1) == 0);
    assert(spriteAlphaAt(0.675).isClose(0.075));
}

/// A sprite's falloff sampled on the brightness field's elliptical grid.
struct FieldStamp
{
    int radiusX, radiusY, sizeX, sizeY;
    float[] values;

    /// The stamp of a sprite `radius` canvas pixels across (`variable-typographic-ascii.ts:203-219`).
    static FieldStamp of(double radius) @safe pure nothrow
    {
        FieldStamp s;
        const fx = radius * fieldScaleX, fy = radius * fieldScaleY;
        s.radiusX = cast(int) ceil(fx);
        s.radiusY = cast(int) ceil(fy);
        s.sizeX = s.radiusX * 2 + 1;
        s.sizeY = s.radiusY * 2 + 1;
        s.values = new float[s.sizeX * s.sizeY];
        foreach (y; -s.radiusY .. s.radiusY + 1)
            foreach (x; -s.radiusX .. s.radiusX + 1)
                s.values[(y + s.radiusY) * s.sizeX + x + s.radiusX] =
                    cast(float) spriteAlphaAt(sqrt((x / fx) ^^ 2 + (y / fy) ^^ 2));
        return s;
    }
}

/// A particle, in source-canvas pixels and pixels per step.
struct Particle
{
    double x = 0, y = 0, vx = 0, vy = 0;
}

/// The two attractors' centres at time `ms` (`variable-typographic-ascii.ts:299-302`).
struct Attractors
{
    double x1, y1, x2, y2;

    ///
    static Attractors at(double ms) @safe pure nothrow @nogc
        => Attractors(cos(ms * 0.0007) * canvasW * 0.25 + canvasW / 2.0,
            sin(ms * 0.0011) * canvasH * 0.3 + canvasH / 2.0,
            cos(ms * 0.0013 + PI) * canvasW * 0.2 + canvasW / 2.0,
            sin(ms * 0.0009 + PI) * canvasH * 0.25 + canvasH / 2.0);
}

/**
The particles, the glowing source canvas and the brightness field. Large
(about 400 KiB): allocate it (`new Simulation`), then `reset`.
*/
struct Simulation
{
    /// Milliseconds per step: pretext's frame at 60 fps.
    enum double stepMs = 1000.0 / 60;
    /// The most steps one `advance` runs (a stalled frame does not race to catch up).
    enum maxStepsPerAdvance = 4;

    Particle[particleCount] particles;
    /// The brightness field, `fieldCols` × `fieldRows`, each in [0, 1].
    float[fieldCols * fieldRows] field;
    /// The source canvas, premultiplied white (`glow`) and its alpha (`cover`).
    float[canvasW * canvasH] glow, cover;
    /// Simulated time, in milliseconds.
    double nowMs = 0;
    private double pending_ = 0;
    private ulong rng_;
    private FieldStamp particleStamp_, largeStamp_, smallStamp_;

    /// Places the particles on a ring around the centre (`variable-typographic-ascii.ts:160-170`).
    void reset(ulong seed) @safe pure nothrow
    {
        rng_ = seed ? seed : 0x9E3779B97F4A7C15;
        nowMs = 0;
        pending_ = 0;
        field[] = 0;
        glow[] = 0;
        cover[] = 0;
        foreach (ref p; particles)
        {
            const angle = random * PI * 2, radius = random * 40 + 20;
            p.x = canvasW / 2.0 + cos(angle) * radius;
            p.y = canvasH / 2.0 + sin(angle) * radius;
            p.vx = (random - 0.5) * 0.8;
            p.vy = (random - 0.5) * 0.8;
        }
        particleStamp_ = FieldStamp.of(spriteR);
        largeStamp_ = FieldStamp.of(largeAttractorR);
        smallStamp_ = FieldStamp.of(attractorR);
    }

    /// A uniform double in [0, 1) (splitmix64).
    double random() @safe pure nothrow @nogc
    {
        ulong z = (rng_ += 0x9E3779B97F4A7C15);
        z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) * 0x94D049BB133111EB;
        return ((z ^ (z >> 31)) >> 11) * (1.0 / (1UL << 53));
    }

    /**
    Advances by `seconds` of wall time: as many whole 60 fps steps as have
    accrued (at most `maxStepsPerAdvance`). Returns the steps run.
    */
    int advance(double seconds) @safe pure nothrow @nogc
    {
        pending_ = min(pending_ + seconds * 1000, (maxStepsPerAdvance + 0.5) * stepMs);
        int n;
        while (pending_ >= stepMs)
        {
            pending_ -= stepMs;
            step();
            ++n;
        }
        return n;
    }

    /// One frame of pretext's `render` (`variable-typographic-ascii.ts:298-369`), `stepMs` on.
    void step() @safe pure nothrow @nogc
    {
        nowMs += stepMs;
        const a = Attractors.at(nowMs);
        foreach (ref p; particles)
        {
            const d1x = a.x1 - p.x, d1y = a.y1 - p.y, d2x = a.x2 - p.x, d2y = a.y2 - p.y;
            const dist1 = d1x * d1x + d1y * d1y, dist2 = d2x * d2x + d2y * d2y;
            const first = dist1 < dist2;
            const ax = first ? d1x : d2x, ay = first ? d1y : d2y;
            const dist = sqrt(min(dist1, dist2)) + 1;
            const force = first ? attractorForce1 : attractorForce2;
            p.vx += ax / dist * force;
            p.vy += ay / dist * force;
            p.vx += (random - 0.5) * 0.25;
            p.vy += (random - 0.5) * 0.25;
            p.vx *= 0.97;
            p.vy *= 0.97;
            p.x += p.vx;
            p.y += p.vy;
            if (p.x < -spriteR) p.x += canvasW + spriteR * 2;
            if (p.x > canvasW + spriteR) p.x -= canvasW + spriteR * 2;
            if (p.y < -spriteR) p.y += canvasH + spriteR * 2;
            if (p.y > canvasH + spriteR) p.y -= canvasH + spriteR * 2;
        }

        // The source canvas: black at 0.18 over it, then the sprites added ('lighter').
        foreach (i; 0 .. glow.length)
        {
            glow[i] *= 0.82f;
            cover[i] = cover[i] * 0.82f + 0.18f;
        }
        foreach (ref p; particles)
            sprite(p.x, p.y, spriteR);
        sprite(a.x1, a.y1, largeAttractorR);
        sprite(a.x2, a.y2, attractorR);

        // The brightness field.
        foreach (ref v; field)
            v *= cast(float) fieldDecay;
        foreach (ref p; particles)
            splat(p.x, p.y, particleStamp_);
        splat(a.x1, a.y1, largeStamp_);
        splat(a.x2, a.y2, smallStamp_);
    }

    // A white radial sprite of radius `r` centred on (cx, cy), added.
    private void sprite(double cx, double cy, int r) @safe pure nothrow @nogc
    {
        const x0 = max(0, cast(int) floor(cx - r)), x1 = min(canvasW, cast(int) ceil(cx + r));
        const y0 = max(0, cast(int) floor(cy - r)), y1 = min(canvasH, cast(int) ceil(cy + r));
        foreach (y; y0 .. y1)
            foreach (x; x0 .. x1)
            {
                const dx = x + 0.5 - cx, dy = y + 0.5 - cy, d2 = dx * dx + dy * dy;
                if (d2 >= r * r)
                    continue;
                const al = cast(float) spriteAlphaAt(sqrt(d2) / r);
                const i = y * canvasW + x;
                glow[i] = min(1.0f, glow[i] + al);
                cover[i] = min(1.0f, cover[i] + al);
            }
    }

    // `splatFieldStamp` (`variable-typographic-ascii.ts:221-237`).
    private void splat(double cx, double cy, in FieldStamp s) @safe pure nothrow @nogc
    {
        const gx = cast(int) floor(cx * fieldScaleX + 0.5), gy = cast(int) floor(cy * fieldScaleY + 0.5);
        foreach (y; -s.radiusY .. s.radiusY + 1)
        {
            const fy = gy + y;
            if (fy < 0 || fy >= fieldRows)
                continue;
            foreach (x; -s.radiusX .. s.radiusX + 1)
            {
                const fx = gx + x;
                if (fx < 0 || fx >= fieldCols)
                    continue;
                const v = s.values[(y + s.radiusY) * s.sizeX + x + s.radiusX];
                if (v == 0)
                    continue;
                auto f = &field[fy * fieldCols + fx];
                *f = min(1.0f, *f + v);
            }
        }
    }

    /// Cell (`row`, `col`)'s brightness byte: its 2 × 2 field samples averaged.
    ubyte level(int row, int col) const scope @safe pure nothrow @nogc
    {
        const base = row * fieldOversample * fieldCols + col * fieldOversample;
        double sum = 0;
        foreach (sy; 0 .. fieldOversample)
            foreach (sx; 0 .. fieldOversample)
                sum += field[base + sy * fieldCols + sx];
        return cast(ubyte) min(255, cast(int) (sum / (fieldOversample * fieldOversample) * 255));
    }

    /// The source canvas as straight RGBA (`canvasW` × `canvasH` × 4 bytes).
    void sourceRgba(scope ubyte[] rgba) const @safe pure nothrow @nogc
    in (rgba.length >= canvasW * canvasH * 4)
    {
        foreach (i; 0 .. glow.length)
        {
            const a = cover[i], v = a > 0 ? min(1.0f, glow[i] / a) : 0;
            const c = cast(ubyte) (v * 255 + 0.5f);
            rgba[i * 4 .. i * 4 + 3] = c;
            rgba[i * 4 + 3] = cast(ubyte) (a * 255 + 0.5f);
        }
    }
}

/// The same seed runs the same simulation; steps follow wall time at 60 fps.
@("ascii_model.Simulation.deterministic")
@safe pure nothrow unittest
{
    auto a = new Simulation, b = new Simulation;
    a.reset(42);
    b.reset(42);
    assert(a.advance(0.010) == 0);   // under one frame: nothing yet
    assert(a.advance(0.010) == 1);   // 20 ms: one step, 3.3 ms carried
    foreach (_; 0 .. 30)
        b.step();
    foreach (_; 0 .. 29)
        a.step();
    assert(a.particles == b.particles && a.field == b.field);
    assert(a.advance(10) == Simulation.maxStepsPerAdvance);
}

/// The field lights up around the particles and stays within [0, 1].
@("ascii_model.Simulation.fieldAndSource")
@safe pure nothrow unittest
{
    auto s = new Simulation;
    s.reset(7);
    foreach (_; 0 .. 120)
        s.step();
    int lit;
    foreach (r; 0 .. rows)
        foreach (c; 0 .. cols)
            lit += s.level(r, c) > 8;
    assert(lit > 20 && lit < rows * cols);
    foreach (v; s.field)
        assert(v >= 0 && v <= 1);
    auto rgba = new ubyte[canvasW * canvasH * 4];
    s.sourceRgba(rgba);
    assert(rgba[3] == 255, "the fade makes the canvas opaque black");
    const a = Attractors.at(s.nowMs);
    const centre = (cast(int) a.y1 * canvasW + cast(int) a.x1) * 4;
    assert(rgba[centre] > 100, "the large attractor glows");
}

/// One glyph of a proportional row.
struct PropGlyph
{
    float x;
    char ch;
    ubyte variant, alpha;
}

/**
Row `row` through `lut`: the proportional glyphs (spaces only advance) at
their x from the row's start into `prop` (returning how many), the
monospace text into `mono`, and the row's width into `width`.
*/
size_t layoutRow(in Simulation s, in Cell[256] lut, int row, scope PropGlyph[] prop, scope char[] mono,
    out float width) @safe pure nothrow @nogc
in (prop.length >= cols && mono.length >= cols)
{
    float x = 0;
    size_t n;
    foreach (col; 0 .. cols)
    {
        const c = lut[s.level(row, col)];
        mono[col] = c.mono;
        if (c.prop != ' ')
            prop[n++] = PropGlyph(x, c.prop, c.variant, c.alpha);
        x += c.width;
    }
    width = x;
    return n;
}

/// A dark field is all spaces: one space width per column.
@("ascii_model.layoutRow.darkRow")
@safe pure nothrow unittest
{
    auto s = new Simulation;
    s.reset(1);
    immutable PaletteEntry[1] p = [PaletteEntry('@', 2, 9, 1)];
    const lut = buildLookup(p[], 4);
    PropGlyph[cols] g;
    char[cols] m;
    float w;
    assert(layoutRow(*s, lut, 0, g[], m[], w) == 0 && w == 4 * cols && m[0] == ' ');
}
