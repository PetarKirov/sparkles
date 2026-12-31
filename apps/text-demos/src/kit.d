/**
What every demo shares: the fonts (as `sparkles:text-layout` faces and as
the Vulkan canvas's flow faces, one-to-one), text drawing from prepared
lines, colours, easing, and a handful of pixel widgets.

Faces come from one directory (`--font-dir`, by default the bundled
`$SPARKLES_FONTS_PATH`). A style names a family, a weight and a slant; the
kit opens the family's variable file at that `wght` and stacks fallbacks
behind it (Arabic, Hebrew, Devanagari, Thai, CJK, symbols, emoji), each at
the same weight where it is variable.
*/
module kit;

import std.file : exists, read;
import std.math : ceil, cos, PI, pow, round;
import std.path : buildPath;

import sparkles.base.buffer : UniqueBuffer;
import sparkles.font.cluster_shaping : ClusterDirection;
import sparkles.font.errors : Tag;
import sparkles.font.instance : UserCoordinate;
import sparkles.input : InputCapabilities, PointerAction, PointerEvent, WheelEvent;
import sparkles.ui.components.scroll_body : scrollSeconds;
public import sparkles.ui.pointer_affordance : Affordance;
import sparkles.ui.scroll_axis : ScrollAxis;
import sparkles.ui.state : Axis;
import sparkles.ui.tokens : TargetCapabilities;
import sparkles.shaders : v4, vec4;
import sparkles.text_layout;
import sparkles.ui.canvas : GlyphRecord;
import sparkles.ui.geometry : Size;
import sparkles.ui.image : ImageData, ImageHandle, ImageRegistry;
import sparkles.ui_app.native_loop : NativeCanvas;
import sparkles.ui_vulkan.painter : rotationMap;

/// A type family.
enum Family : ubyte { sans, serif, mono }

/// What a run of text is set in.
struct Style
{
    Family family;
    float size = 16;
    int weight = 400;
    bool italic;
    float letterSpacing = 0;
}

/// Straight RGBA from `0xRRGGBB` and an alpha.
vec4 rgb(uint hex, float alpha = 1) @safe pure nothrow @nogc
    => v4(((hex >> 16) & 0xFF) / 255.0f, ((hex >> 8) & 0xFF) / 255.0f, (hex & 0xFF) / 255.0f, alpha);

/// `c` with its alpha scaled by `a`.
vec4 fade(vec4 c, float a) @safe pure nothrow @nogc => v4(c.array[0], c.array[1], c.array[2], c.array[3] * a);

/// Linear interpolation of colours.
vec4 mix(vec4 a, vec4 b, float t) @safe pure nothrow @nogc
    => v4(a.array[0] + (b.array[0] - a.array[0]) * t, a.array[1] + (b.array[1] - a.array[1]) * t,
        a.array[2] + (b.array[2] - a.array[2]) * t, a.array[3] + (b.array[3] - a.array[3]) * t);

/// CSS `cubic-bezier(x1, y1, x2, y2)` at time `t` (Newton then bisection on x).
double cubicBezier(double x1, double y1, double x2, double y2, double t) @safe pure nothrow @nogc
{
    if (t <= 0) return 0;
    if (t >= 1) return 1;
    double bx(double s) => 3 * x1 * s * (1 - s) * (1 - s) + 3 * x2 * s * s * (1 - s) + s * s * s;
    double by(double s) => 3 * y1 * s * (1 - s) * (1 - s) + 3 * y2 * s * s * (1 - s) + s * s * s;
    double lo = 0, hi = 1, s = t;
    foreach (_; 0 .. 40)
    {
        const x = bx(s);
        if (x < t) lo = s; else hi = s;
        s = (lo + hi) / 2;
    }
    return by(s);
}

/// CSS `ease`.
double ease(double t) @safe pure nothrow @nogc => cubicBezier(0.25, 0.1, 0.25, 1, t);

/// `1 - (1 - t)³`.
double easeOutCubic(double t) @safe pure nothrow @nogc => 1 - pow(1 - (t < 0 ? 0 : t > 1 ? 1 : t), 3);

/// Rounds to the nearest whole pixel.
int px(double v) @safe pure nothrow @nogc => cast(int) round(v);

/**
The canvas's flow-face handles for `n` text-layout faces, bound on first
use. They name faces on one canvas generation only: a canvas made again —
the host recovering a lost device, in the same storage — has none of them
bound, so a new generation forgets every handle and binds again.
*/
struct CanvasFaces(size_t n)
{
    private int[n] handles_ = -1;
    private ulong generation_;

    /// Face `id`'s handle on canvas generation `generation`, `bind` making it
    /// when this generation has none (a negative handle is asked again).
    int handle(Bind)(ulong generation, size_t id, scope Bind bind)
    {
        if (generation != generation_)
        {
            handles_[] = -1;
            generation_ = generation;
        }
        auto slot = &handles_[id];
        if (*slot < 0)
            *slot = bind();
        return *slot;
    }
}

/// A handle is bound once per canvas generation: kept while the canvas is the
/// same, bound again on a canvas made again.
@("kit.CanvasFaces.rebindOnNewGeneration")
@safe unittest
{
    CanvasFaces!4 faces;
    int binds;
    int next;
    int bind() @safe { ++binds; return next++; }

    assert(faces.handle(1, 2, &bind) == 0 && binds == 1);
    assert(faces.handle(1, 2, &bind) == 0 && binds == 1, "kept on the same canvas");
    next = 0; // a new canvas hands out handles from 0 again
    assert(faces.handle(2, 3, &bind) == 0 && binds == 2);
    assert(faces.handle(2, 2, &bind) == 1 && binds == 3, "the old canvas's handle for 2 is forgotten");
}

/// The fonts, the paragraph engine, and drawing.
final class Kit
{
    TextEngine* engine;
    NativeCanvas* canvas; /// valid during a frame's paint only
    /// Device pixels per CSS pixel: pages work in CSS pixels, the kit draws in device pixels.
    double scale = 1;
    private string dir_;
    private const(ubyte)[][string] files_;
    private Object[] maps_;
    private FaceId[string] faces_;
    private CanvasFaces!(TextEngine.maxFaces) canvasFaces_;
    private Font[string] fonts_;
    private Paragraph scratch_;
    private UniqueBuffer!GlyphRecord run_; // the run being drawn
    /// Images pages draw: RGBA the page owns, registered here (the shell binds it each frame).
    ImageRegistry images;

    ///
    this(string fontDir)
    {
        engine = new TextEngine;
        dir_ = fontDir;
    }

    /// Whether the directory holds the faces the demos need.
    bool ready() => exists(buildPath(dir_, "NotoSans.ttf")) && exists(buildPath(dir_, "NotoSerif.ttf"));

    // A font file, mapped rather than read: the fallbacks run to tens of MiB
    // (CJK 32, each Maple Mono 20, emoji 10), of which text touches a few
    // pages, and reading them whole was most of the time opening the faces.
    private const(ubyte)[] file(string name)
    {
        import std.mmfile : MmFile;

        if (auto b = name in files_)
            return *b;
        const path = buildPath(dir_, name);
        const(ubyte)[] bytes;
        if (exists(path))
        {
            try
            {
                auto m = new MmFile(path);
                maps_ ~= m; // mapped for the kit's life
                bytes = cast(const(ubyte)[]) m[];
            }
            catch (Exception)
                bytes = cast(const(ubyte)[]) read(path);
        }
        files_[name] = bytes;
        return bytes;
    }

    // A face of `name` (member `index`) at `wght` (0: the default instance).
    private FaceId face(string name, uint index, int wght, FaceRole role = FaceRole.text)
    {
        import std.format : format;
        const key = format!"%s#%s@%s"(name, index, wght);
        if (auto f = key in faces_)
            return *f;
        const bytes = file(name);
        FaceId id;
        if (bytes.length)
        {
            UserCoordinate[1] c = [UserCoordinate(Tag("wght"), wght << 16)];
            auto r = engine.openFace(bytes, index, wght ? c[] : null, role);
            if (r.hasValue)
                id = r.value;
        }
        faces_[key] = id;
        return id;
    }

    /// The font for `s`: its family's face at its weight, and the fallbacks.
    Font font(in Style s)
    {
        import std.format : format;
        const key = format!"%s/%s/%s"(s.family, s.weight, s.italic);
        Font f;
        if (auto cached = key in fonts_)
            f = *cached;
        else
        {
            const w = s.weight;
            FaceId primary;
            final switch (s.family)
            {
            case Family.sans:
                primary = face(s.italic ? "NotoSans-Italic.ttf" : "NotoSans.ttf", 0, w);
                break;
            case Family.serif:
                primary = face(s.italic ? "NotoSerif-Italic.ttf" : "NotoSerif.ttf", 0, w);
                break;
            case Family.mono:
                primary = face(w >= 600 ? (s.italic ? "MapleMono-NF-CN-BoldItalic.ttf" : "MapleMono-NF-CN-Bold.ttf")
                    : (s.italic ? "MapleMono-NF-CN-Italic.ttf" : "MapleMono-NF-CN-Regular.ttf"), 0, 0);
                break;
            }
            // A directory with only the faces `ready` asks for: an absent
            // italic is set upright, an absent mono in the sans, so every
            // style has a primary face (unset, the first fallback present
            // would be the primary, or none, and nothing would prepare).
            if (!primary.valid)
                primary = face(s.family == Family.serif ? "NotoSerif.ttf" : "NotoSans.ttf", 0, w);
            const wf = w < 100 ? 100 : w > 900 ? 900 : w;
            f.stack = FontStack(primary, face("NotoSansArabic.ttf", 0, wf), face("NotoSansHebrew.ttf", 0, wf),
                face("NotoSansDevanagari.ttf", 0, wf), face("NotoSansCJK-VF.otf.ttc", 2, wf),
                face("NotoSansThai.ttf", 0, wf), face("NotoSansSymbols2-Regular.otf", 0, 0),
                face("NotoColorEmoji.ttf", 0, 0, FaceRole.emoji));
            fonts_[key] = f;
        }
        f.size = s.size;
        f.letterSpacing = s.letterSpacing;
        return f;
    }

    /// Prepares `text` in `s` into `p`.
    void prepare(ref Prepared p, const(char)[] text, in Style s, in PrepareOptions o = PrepareOptions.init)
    {
        const r = .prepare(*engine, p, text, font(s), o);
        assert(r.hasValue, "preparing demo text failed");
    }

    /// Prepares `items` into `p`.
    void prepareInline(ref Prepared p, const(InlineItem)[] items, in PrepareOptions o = PrepareOptions.init)
    {
        const r = .prepareInline(*engine, p, items, o);
        assert(r.hasValue, "preparing demo items failed");
    }

    /// ditto, keeping the glyphs it measures with, which `drawLine` draws.
    void prepare(ref Paragraph p, const(char)[] text, in Style s, in PrepareOptions o = PrepareOptions.init)
    {
        const r = p.glyphs.prepare(*engine, p.prepared, text, font(s), o);
        assert(r.hasValue, "preparing demo text failed");
    }

    /// ditto
    void prepareInline(ref Paragraph p, const(InlineItem)[] items, in PrepareOptions o = PrepareOptions.init)
    {
        const r = p.glyphs.prepareInline(*engine, p.prepared, items, o);
        assert(r.hasValue, "preparing demo items failed");
    }

    /// `text`'s advance in `s`, fallback included.
    float width(const(char)[] text, in Style s) => engine.width(font(s), text);

    /// The ascender and descender of `s`'s primary face, in pixels.
    float ascent(in Style s) => engine.ascent(font(s));
    /// ditto
    float descent(in Style s) => engine.descent(font(s));

    // The canvas's flow face for text-layout face `id`.
    private int canvasFace(FaceId id)
    {
        if (!id.valid || canvas is null)
            return -1;
        return canvasFaces_.handle(canvas.generation, id.value, () {
            const f = &engine.face(id);
            return canvas.flowFace(f.bytes, f.index, f.coordinates, f.contentHash);
        });
    }

    /// The canvas step drawing face `id` at `size` px.
    int step(FaceId id, float size)
    {
        const f = canvasFace(id);
        return f < 0 ? -1 : canvas.flowSizeStep(f, cast(int) (size * scale * 64 + 0.5f));
    }

    /**
    Draws `line` of `p` with its left edge at `x` and its baseline at
    `baseline`. `colourOf(item)` colours each item (null: `colour`);
    `decorate(run, left)` runs before each run's glyphs, with the run's
    absolute left edge, for chips, underlines and boxes. Returns the
    drawn width. A `Paragraph`'s glyphs are the ones it was measured with;
    a bare `Prepared` kept none, and each run is shaped again.
    */
    float drawLine(P)(ref const P p, in LineRange line, float x, float baseline, vec4 colour,
        in PaintOptions options = PaintOptions.init,
        scope vec4 delegate(size_t item) colourOf = null,
        scope void delegate(in LineRun run, float left) decorate = null)
    {
        return lineRuns!((LineRun r) {
            const left = x + r.x;
            if (decorate !is null)
                decorate(r, left);
            if (r.box || !r.text.length)
                return;
            const info = p.itemInfo[r.item];
            const id = info.font.stack.faces[r.face == noFace ? 0 : r.face];
            const st = step(id, info.font.size);
            if (st < 0)
                return;
            const c = colourOf is null ? colour : colourOf(r.item);
            static if (is(P == Paragraph))
            {
                run_.clear(releaseStorage: false);
                placedGlyphs!((PlacedGlyph g) {
                    run_ ~= GlyphRecord(g.glyph, g.x * scale, g.y * scale, g.at);
                })(p.glyphs, p.prepared, r);
                canvas.flowGlyphsPx(st, run_[], x * scale, px(baseline * scale), c);
            }
            else
                // Letter spacing as prepare measured it, after each grapheme in
                // the run's direction, laid between the run's shaped glyphs.
                canvas.flowTextAtBaselinePx(st, r.text, px(left * scale), px(baseline * scale), c,
                    r.rtl ? ClusterDirection.rtl : ClusterDirection.ltr, info.font.letterSpacing * scale);
        })(preparedOf(p), line, options);
    }

    /**
    A one-line label: `text` in `s` from `x` at `baseline`, unwrapped.
    Returns its width.
    */
    float text(const(char)[] text, in Style s, float x, float baseline, vec4 colour)
    {
        prepare(scratch_, text, s);
        LineRange line;
        if (!nextLine(scratch_, float.infinity, Cursor.init, line))
            return 0;
        return drawLine(scratch_, line, x, baseline, colour);
    }

    /**
    The width `text` in `s` is drawn at by `text`: prepared on its own, as
    one line. A fragment cut from a paragraph is measured this way, so that
    what fits it and what draws it shape the same glyphs from the same cut.
    */
    float drawnWidth(const(char)[] text, in Style s)
    {
        prepare(scratch_, text, s);
        LineRange line;
        return nextLine(scratch_, float.infinity, Cursor.init, line) ? line.width : 0;
    }

    /// A label right-aligned at `right`.
    float textRight(const(char)[] s, in Style st, float right, float baseline, vec4 colour)
    {
        const w = width(s, st);
        return text(s, st, right - w, baseline, colour);
    }

    /// A label centred on `cx`.
    float textCentred(const(char)[] s, in Style st, float cx, float baseline, vec4 colour)
    {
        const w = width(s, st);
        return text(s, st, cx - w / 2, baseline, colour);
    }

    /**
    The baseline of a line box `lineHeight` tall whose top is `top`, for
    text in `s`: CSS's half-leading puts the ascender-to-descender box in
    its middle.
    */
    float baselineIn(double top, double lineHeight, in Style s)
    {
        const a = ascent(s), d = descent(s);
        return cast(float) (top + (lineHeight - (a + d)) / 2 + a);
    }

    /**
    Draws all of `p` wrapped at `width` from (`x`, `top`), one line every
    `lineHeight`, right-aligned when the paragraph is right-to-left.
    Returns the height drawn. `s` places the baseline.
    */
    double paragraph(P)(ref const P p, double x, double top, double width, double lineHeight, in Style s,
        vec4 colour, in PaintOptions options = PaintOptions.init)
    {
        double y = top;
        const rtl = (p.baseLevel & 1) != 0;
        LineRange line;
        for (Cursor at; nextLine(p, cast(float) width, at, line); at = line.end)
        {
            const lx = rtl && options.justify != options.justify ? x + width - line.width : x;
            drawLine(p, line, cast(float) lx, baselineIn(y, lineHeight, s), colour, options);
            y += lineHeight;
        }
        return y - top;
    }

    /**
    Fills the polygon `points` (x, y pairs, even-odd), a row of pixels at a
    time: what the canvas's quads cannot draw.
    */
    void polygon(scope const(double)[2][] points, vec4 c)
    {
        import std.algorithm : sort;
        if (points.length < 3)
            return;
        double[2][64] scaled;
        if (points.length > scaled.length)
            return;
        foreach (i, q; points)
            scaled[i] = [q[0] * scale, q[1] * scale];
        points = scaled[0 .. points.length];
        double top = points[0][1], bottom = top;
        foreach (q; points)
        {
            top = q[1] < top ? q[1] : top;
            bottom = q[1] > bottom ? q[1] : bottom;
        }
        double[64] xs;
        for (int y = px(top); y < px(bottom); ++y)
        {
            const sy = y + 0.5;
            size_t n;
            foreach (i; 0 .. points.length)
            {
                const a = points[i], b = points[(i + 1) % points.length];
                if ((a[1] <= sy) != (b[1] <= sy) && n < xs.length)
                    xs[n++] = a[0] + (sy - a[1]) / (b[1] - a[1]) * (b[0] - a[0]);
            }
            sort(xs[0 .. n]);
            for (size_t i = 0; i + 1 < n; i += 2)
                if (px(xs[i + 1]) > px(xs[i]))
                    canvas.fillPx(px(xs[i]), y, px(xs[i + 1]) - px(xs[i]), 1, c);
        }
    }

    /// Fills a rectangle given in fractional pixels.
    void fill(double x, double y, double w, double h, vec4 c)
    {
        const x0 = px(x * scale), y0 = px(y * scale);
        canvas.fillPx(x0, y0, px((x + w) * scale) - x0, px((y + h) * scale) - y0, c);
    }

    /// Clips drawing to a rectangle (one clip at a time, as the canvas has).
    void clip(double x, double y, double w, double h)
    {
        const x0 = px(x * scale), y0 = px(y * scale);
        canvas.clipPx(x0, y0, px((x + w) * scale) - x0, px((y + h) * scale) - y0);
    }

    /// A drop shadow of a rounded box, as CSS `box-shadow` draws one.
    void shadow(double x, double y, double w, double h, double r, double blur, double spread, vec4 c,
        double dx = 0, double dy = 0)
    {
        const x0 = px(x * scale), y0 = px(y * scale);
        canvas.shadowPx(x0, y0, px((x + w) * scale) - x0, px((y + h) * scale) - y0, cast(float) (r * scale),
            cast(float) (blur * scale), cast(float) (spread * scale), c, cast(float) (dx * scale),
            cast(float) (dy * scale));
    }

    /// A rounded rectangle.
    void rounded(double x, double y, double w, double h, double r, vec4 c)
    {
        const x0 = px(x * scale), y0 = px(y * scale);
        canvas.roundedPx(x0, y0, px((x + w) * scale) - x0, px((y + h) * scale) - y0, cast(float) (r * scale), c);
    }

    /// Registers straight RGBA pixels (borrowed: they must outlive their use).
    ImageHandle addImage(const(ubyte)[] rgba, int w, int h) => images.register(rgba, Size(w, h));

    /// Replaces an image's pixels (re-uploaded on its next draw).
    void replaceImage(ImageHandle handle, const(ubyte)[] rgba, int w, int h)
        => images.replace(handle, ImageData(rgba: rgba, size: Size(w, h)));

    /// Draws all of a `srcW` × `srcH` image into the rectangle.
    void image(ImageHandle handle, double x, double y, double w, double h, int srcW, int srcH)
    {
        const x0 = px(x * scale), y0 = px(y * scale);
        canvas.imageSourcePx(handle, x0, y0, px((x + w) * scale) - x0, px((y + h) * scale) - y0, 0, 0, srcW, srcH);
    }

    /**
    Draws all of a `srcW` × `srcH` image into the rectangle, turned `angle`
    radians clockwise about its centre, on the GPU: the image is uploaded
    once, whatever the angle.
    */
    void imageTurned(ImageHandle handle, double x, double y, double w, double h, double angle,
        int srcW, int srcH)
        => canvas.imageMappedPx(handle, cast(float) (x * scale), cast(float) (y * scale),
            cast(float) (w * scale), cast(float) (h * scale), rotationMap(angle), 0, 0, srcW, srcH);

    /// A filled circle.
    void circle(double cx, double cy, double r, vec4 c) => rounded(cx - r, cy - r, 2 * r, 2 * r, r, c);
}

/// A horizontal slider in pixels: label, track and value.
struct Slider
{
    string label;
    double value, min, max;
    double step = 1;
    private int x_, y_, w_;
    private bool dragging_;

    /// Draws at (`x`, `y`) `w` wide (36 px tall); `format` renders the value.
    void draw(Kit kit, int x, int y, int w, vec4 ink, vec4 accent, string valueText)
    {
        x_ = x;
        y_ = y;
        w_ = w;
        const st = Style(Family.sans, 13, 500);
        kit.text(label, st, x, y + 13, fade(ink, 0.7f));
        kit.textRight(valueText, st, x + w, y + 13, ink);
        if (w <= 0)
            return;
        const t = fraction;
        kit.rounded(x, y + 22, w, 4, 2, fade(ink, 0.15f));
        kit.rounded(x, y + 22, w * t, 4, 2, accent);
        kit.circle(x + w * t, y + 24, dragging_ ? 9 : 8, accent);
    }

    /**
    How far along the track the value is, from 0 to 1. A range a narrow
    page closed to one value (`min == max`) is full: the value is its
    maximum.
    */
    double fraction() const @safe pure nothrow @nogc
    {
        const span = max - min;
        const t = span > 0 ? (value - min) / span : 1.0;
        return t < 0 ? 0 : t > 1 ? 1 : t;
    }

    /// Handles a pointer event; true when the value changed.
    bool event(in PointerEvent e)
    {
        const inside = e.pos.x >= x_ - 10 && e.pos.x <= x_ + w_ + 10 && e.pos.y >= y_ + 10 && e.pos.y <= y_ + 38;
        if (e.action == PointerAction.press && inside)
            dragging_ = true;
        else if (e.action == PointerAction.release || e.action == PointerAction.leave)
        {
            dragging_ = false;
            return false;
        }
        if (!dragging_ || !(e.action == PointerAction.press || e.action == PointerAction.drag
                || e.action == PointerAction.move))
            return false;
        const t = w_ > 0 ? (e.pos.x - x_) / cast(double) w_ : 0;
        double v = min + (t < 0 ? 0 : t > 1 ? 1 : t) * (max - min);
        v = round(v / step) * step;
        if (v == value)
            return false;
        value = v;
        return true;
    }

    /// Whether a drag is under way.
    bool dragging() const => dragging_;
}

@("kit.Slider.fraction.closedRange")
@safe pure nothrow @nogc unittest
{
    // Rich Text at 340 px closes its width range to [260, 260]: the
    // fraction stays a number (0 / 0 drew a bar 2^31 px wide).
    assert(Slider("", 260, 260, 260).fraction == 1);
    assert(Slider("", 300, 200, 600).fraction == 0.25);
    assert(Slider("", 100, 200, 600).fraction == 0 && Slider("", 900, 200, 600).fraction == 1);
}

/// A clickable rectangle, remembered from the last frame.
struct HitBox
{
    double x = 0, y = 0, w = 0, h = 0;

    bool contains(double px, double py) const => px >= x && px < x + w && py >= y && py < y + h;
}

/// The shell's frame context, handed to a page.
struct Frame
{
    Kit kit;
    /// The page's area, in CSS pixels (the kit scales them to the device's).
    double x = 0, y = 0, width = 0, height = 0;
    /// Seconds since the app started, and since the last frame (capped).
    double time = 0, dt = 0;
    /// The pointer, in CSS pixels; NaN when it is not over the window.
    double pointerX = double.nan, pointerY = double.nan;
    /// Set by a page that animates: another frame follows.
    bool animating;
    /// The kind of element under the pointer (`INP29`): the shell resolves
    /// its shape from the toolkit's one table, so no page picks one.
    Affordance cursor;
    /// The press that began on it is held: a dragged element grabs.
    bool cursorHeld;
    /// What the window can show and how it is pointed at: a page's scroll
    /// adopts them (`SCV14`, $(LREF PageScroll)).
    TargetCapabilities target;
    /// ditto
    InputCapabilities input;
    /// Time spent laying text out this frame, by the page's own account (µs).
    double layoutMicros = 0;
    /// Set by a page that drew its own credit; otherwise the shell draws it.
    bool creditDrawn;
}

/**
A page's vertical scroll, in CSS pixels: one `SCV14` axis, so a page eases,
flings and clamps as every other scroller does. A wheel notch moves it
`notchPx`; a page calls $(LREF PageScroll.begin) before painting for where
to draw from, and $(LREF PageScroll.end) once it knows its content's height.
*/
struct PageScroll
{
    /// The CSS pixels one wheel notch moves.
    enum double notchPx = 40;

    /// The axis, its position in pixels.
    ScrollAxis axis = ScrollAxis(Axis.y);

    /// A wheel event: a notch eases, a trackpad follows the fingers and
    /// flings when they lift.
    void wheel(in WheelEvent w) @safe nothrow @nogc
    {
        WheelEvent px = w;
        px.dy = 0;
        px.fdy = cast(float)(w.exactY * notchPx);
        axis.wheel(px, scrollSeconds());
    }

    /// The frame begins: the motion advances by its `dt` on what its target
    /// can show; another frame is asked for while it moves. Returns where
    /// the page is scrolled to.
    double begin(ref Frame f) @safe pure nothrow @nogc
    {
        axis.adopt(f.target, f.input);
        if (axis.tick(cast(float) f.dt))
            f.animating = true;
        return axis.offset + axis.frac;
    }

    /// The page's content is `content` pixels tall in a view `viewport`
    /// tall: the position stays within them.
    void end(double content, double viewport) @safe pure nothrow @nogc
    {
        axis.resize(cast(long) ceil(content), cast(long) viewport);
    }
}

/// A notch glides by the pixel in a window and steps at once where a target
/// cannot show a fraction; a trackpad's lift flings in a window only.
@("kit.pageScroll.followsItsTarget")
@safe unittest
{
    Frame window;
    window.target.subCellScroll = true;
    window.dt = 1.0 / 60;
    PageScroll s;
    s.end(4000, 600);
    cast(void) s.begin(window);
    s.wheel(WheelEvent(dy: 1));
    const mid = s.begin(window);
    assert(mid > 0 && mid < PageScroll.notchPx && window.animating, "a notch glides");
    s.wheel(WheelEvent(precise: true, fdy: 0.5f, begins: true));
    foreach (_; 0 .. 4)
        s.wheel(WheelEvent(precise: true, fdy: 0.5f));
    s.wheel(WheelEvent(precise: true, ends: true));
    assert(s.axis.motion.active, "the lift flings");

    Frame cells;
    cells.dt = 1.0 / 60;
    PageScroll t;
    t.end(4000, 600);
    cast(void) t.begin(cells);
    t.wheel(WheelEvent(dy: 1));
    assert(t.begin(cells) == PageScroll.notchPx, "a target without fractions steps at once");
}

/// A prepared paragraph and the glyphs it was measured with: what a page
/// lays out and draws. Lays out as its `Prepared`.
struct Paragraph
{
    Prepared prepared;      ///
    ParagraphGlyphs glyphs; ///
    alias prepared this;
}

private ref const(Prepared) preparedOf(return ref const Prepared p) => p;
private ref const(Prepared) preparedOf(return ref const Paragraph p) => p.prepared;

/// A demo page.
interface Page
{
    /// Its name in the tab bar, and what it shows.
    string name();
    /// ditto
    string blurb();
    /// Who made the demo this page ports, as the page credits them.
    string credit();
    /// Lays out and draws one frame.
    void paint(ref Frame f);
    /// Handles an input event (positions in CSS pixels).
    void event(ref Frame f, in Event e);
}

public import sparkles.input : Event;

@("kit.font.everyStyleFromTheFacesReadyAsksFor")
@system unittest
{
    import std.conv : to;
    import std.file : mkdirRecurse, rmdirRecurse, symlink, tempDir;
    import std.process : environment, thisProcessID;
    import sparkles.test_runner.skip : skipTest;

    // `ready` asks for NotoSans.ttf and NotoSerif.ttf alone. With only
    // those, every style still has a primary face (its family's nearest),
    // and text in it prepares.
    const fonts = environment.get("SPARKLES_FONTS_PATH", "");
    if (!fonts.length || !exists(buildPath(fonts, "NotoSans.ttf")) || !exists(buildPath(fonts, "NotoSerif.ttf")))
        return skipTest("no NotoSans.ttf/NotoSerif.ttf under $SPARKLES_FONTS_PATH");
    const dir = buildPath(tempDir, "text-demos-kit-" ~ thisProcessID.to!string);
    mkdirRecurse(dir);
    scope (exit)
        rmdirRecurse(dir);
    foreach (name; ["NotoSans.ttf", "NotoSerif.ttf"])
        symlink(buildPath(fonts, name), buildPath(dir, name));
    auto kit = new Kit(dir);
    assert(kit.ready);
    foreach (family; [Family.sans, Family.serif, Family.mono])
        foreach (italic; [false, true])
            foreach (weight; [400, 700])
            {
                const st = Style(family, 12, weight, italic);
                assert(kit.font(st).stack.primary.valid);
                Prepared p;
                kit.prepare(p, "frame 1.00 ms", st);
                assert(p.text == "frame 1.00 ms");
            }
}
