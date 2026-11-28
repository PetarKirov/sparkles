/**
The narrow waist between the prototype viewer and a layout prototype
(version $(LREF waistVersion)).

A prototype is a pure D library with its own core, layout engine and paint
output. The viewer hosts it through a thin adapter module that speaks only
what this module declares:

$(LIST
    $(LI $(B in): a $(LREF Surface) (its size and unit), the frame's
        `sparkles.input` events with positions already in surface units, and
        the frame clock;)
    $(LI $(B service): a $(LREF TextMeasure), answered by the same font stack
        the canvas draws with, so a prototype's wrapping, min/max-content and
        baselines agree with what is drawn;)
    $(LI $(B out): a $(LREF Scene) of seven ops.)
)

The module depends on nothing but druntime, so a prototype's core may import
it (the q9-grid core does, for `TextMeasure`) without learning about the host.
Everything here is `@safe pure nothrow @nogc`.
*/
module waist;

/// Bumped on any change a prototype adapter must follow.
enum uint waistVersion = 1;

// ── in: the surface ─────────────────────────────────────────────────────────

/// What a surface's lengths count.
enum Unit : ubyte
{
    px,    /// device pixels: proportional text, fluid lengths (the GUI arm)
    cells, /// character cells: one code point a cell (the TUI arm, or a cell prototype in a window)
}

/**
The surface a frame is laid out for. `w` and `h` are in `unit`; a cell surface
shown in a window is drawn at `cellW` × `cellH` pixels a cell (1 × 1 on the
terminal). `scale` is the window's device-pixel ratio, for a prototype that
wants density-independent lengths (none does yet).
*/
struct Surface
{
    int w, h;
    Unit unit;
    float scale = 1;
    int cellW = 1, cellH = 1;
}

/// The frame clock: what a prototype's animations read.
struct Clock
{
    /// Milliseconds on the viewer's clock (slowed, paused or stepped), from 0.
    int nowMs;
    /// Milliseconds the clock advanced since the last frame (0 when paused).
    int deltaMs;
    /// The frame's number, from 0.
    uint frame;
}

// ── service: text measurement ──────────────────────────────────────────────

/// A face's vertical metrics at one size, in 1/64 px.
struct FontMetrics
{
    int ascent64;  /// baseline to the top of the line's glyph box, positive
    int descent64; /// baseline to its bottom, positive
    int lineGap64; ///
}

/**
Text measurement, as a context pointer and two functions (so a pure core can
hold one without templates). Sizes and lengths are 1/64 px; `size64` is the em.

The functions are declared `pure` although the viewer's are backed by the
canvas's shaper: measurement is a deterministic function of (run, size) whose
results the font stack caches, which is the purity a layout pass needs. The
viewer casts its implementation to this type at the one place it builds one.

Break opportunities and clusters are not functions here: the prototypes break
at spaces (`Wrap.words`) or anywhere between code points (`Wrap.chars`), and
the helpers below implement both over `advance64`. Measuring a word as one
run keeps kerning within it; a space is measured on its own. The host draws
each word at the pen position these helpers computed, so what is drawn
occupies exactly what was measured.
*/
struct TextMeasure
{
    alias AdvanceFn = int function(const(void)* ctx, scope const(char)[] run, int size64)
        @safe pure nothrow @nogc;
    alias MetricsFn = FontMetrics function(const(void)* ctx, int size64) @safe pure nothrow @nogc;

    const(void)* ctx;
    AdvanceFn advanceFn;
    MetricsFn metricsFn;
    /// Sizes are quantised to this many 1/64 px before measuring and drawing
    /// (¼ px), so the glyph atlas and the shaping cache see sizes repeat.
    int quantum64 = 16;

    /// Whether a font stands behind this (otherwise text is a cell a code point).
    bool isSet() const scope @safe pure nothrow @nogc => advanceFn !is null;

    /// The advance of `run`, an unbreakable piece of text, at `size64`.
    int advance64(scope const(char)[] run, int size64) const scope @safe pure nothrow @nogc
        => advanceFn is null ? cast(int) codePoints(run) * 64 : advanceFn(ctx, run, quantise(size64));

    /// Vertical metrics at `size64`.
    FontMetrics metrics(int size64) const scope @safe pure nothrow @nogc
        => metricsFn is null ? FontMetrics(48, 16, 0) : metricsFn(ctx, quantise(size64));

    /// `size64` rounded to the quantum (never below one quantum).
    int quantise(int size64) const scope @safe pure nothrow @nogc
    {
        const q = quantum64 > 0 ? quantum64 : 1;
        const r = (size64 + q / 2) / q * q;
        return r < q ? q : r;
    }
}

/// Code points in `s` (a terminal draws one a cell).
size_t codePoints(scope const(char)[] s) @safe pure nothrow @nogc
{
    size_t n;
    foreach (c; s)
        n += (c & 0xC0) != 0x80;
    return n;
}

/// The end of the code point starting at `i`.
size_t nextCodePoint(scope const(char)[] s, size_t i) @safe pure nothrow @nogc
{
    i++;
    while (i < s.length && (s[i] & 0xC0) == 0x80)
        i++;
    return i;
}

/// One laid-out line: `text[from .. to]`, `width64` wide; the words' pen
/// positions are recomputed by $(LREF eachWord).
struct LineSpan
{
    size_t from, to;
    int width64;
}

/// The width of the words of `line` laid out on one line, single spaces
/// between them (runs of spaces collapse to one, as CSS's `white-space: normal`).
int lineWidth64(in TextMeasure m, scope const(char)[] line, int size64) @safe pure nothrow @nogc
{
    int w, words;
    const sp = m.advance64(" ", size64);
    eachWordSpan(line, (size_t a, size_t b) {
        w += (words++ ? sp : 0) + m.advance64(line[a .. b], size64);
    });
    return w;
}

/// Calls `sink(from, to)` for each space-separated word of `s`.
void eachWordSpan(Sink)(scope const(char)[] s, scope Sink sink)
{
    size_t i;
    while (i < s.length)
    {
        while (i < s.length && s[i] == ' ')
            i++;
        const a = i;
        while (i < s.length && s[i] != ' ')
            i++;
        if (i > a)
            sink(a, i);
    }
}

/// Each word of `line` with its pen position (1/64 px from the line's start),
/// as $(LREF lineWidth64) lays them out: what a host draws.
void eachWord(Sink)(in TextMeasure m, scope const(char)[] line, int size64, scope Sink sink)
{
    int pen, words;
    const sp = m.advance64(" ", size64);
    eachWordSpan(line, (size_t a, size_t b) {
        if (words++)
            pen += sp;
        sink(line[a .. b], pen);
        pen += m.advance64(line[a .. b], size64);
    });
}

/// Max-content: the text on one line.
int maxContent64(in TextMeasure m, scope const(char)[] s, int size64) @safe pure nothrow @nogc
    => lineWidth64(m, s, size64);

/**
Min-content: the widest unbreakable piece — the longest word when `words`,
else the widest code point (a break-anywhere text).
*/
int minContent64(in TextMeasure m, scope const(char)[] s, int size64, bool words) @safe pure nothrow @nogc
{
    int widest;
    if (words)
        eachWordSpan(s, (size_t a, size_t b) {
            const w = m.advance64(s[a .. b], size64);
            if (w > widest)
                widest = w;
        });
    else
        for (size_t i; i < s.length; )
        {
            const j = nextCodePoint(s, i);
            if (s[i] != ' ')
            {
                const w = m.advance64(s[i .. j], size64);
                if (w > widest)
                    widest = w;
            }
            i = j;
        }
    return widest;
}

/**
Greedy line breaking of `s` into lines no wider than `max64`, at spaces. A
word wider than a line is cut into the longest prefixes that fit (at least one
code point each), so every line is whole pieces with single spaces between
them, and $(LREF lineWidth64) of a line's text is the width computed here.
Calls `sink` per line; returns the line count (at least 1).

Both prototype wrap modes break this way in pixels: `Wrap.words` and
`Wrap.chars` differ only in min-content (the longest word against the widest
code point), as CSS's `overflow-wrap: normal` and `anywhere` do. On a
terminal the prototypes keep their own cell breaking.

This is the one breaker: a prototype's core counts lines with it and the
host draws the lines it yields, so the two cannot disagree.
*/
int wrapLines(Sink = typeof(null))(in TextMeasure m, scope const(char)[] s, int size64, int max64,
    scope Sink sink = null)
{
    int lines;
    void emit(LineSpan l)
    {
        lines++;
        static if (!is(Sink == typeof(null)))
            sink(l);
    }

    if (max64 <= 0)
        max64 = int.max;
    const sp = m.advance64(" ", size64);
    bool open;
    LineSpan cur;
    eachWordSpan(s, (size_t a, size_t b) {
        const w = m.advance64(s[a .. b], size64);
        if (open && cur.width64 + sp + w <= max64)
        {
            cur.to = b;
            cur.width64 += sp + w;
            return;
        }
        if (open)
            emit(cur);
        open = true;
        if (w <= max64)
        {
            cur = LineSpan(a, b, w);
            return;
        }
        // An over-long word: the longest prefixes that fit, a line each.
        size_t i = a;
        for (;;)
        {
            size_t j = nextCodePoint(s, i);
            int fit = m.advance64(s[i .. j], size64);
            while (j < b)
            {
                const k = nextCodePoint(s, j);
                const wk = m.advance64(s[i .. k], size64);
                if (wk > max64)
                    break;
                j = k;
                fit = wk;
            }
            cur = LineSpan(i, j, fit);
            if (j >= b)
                break;
            emit(cur);
            i = j;
        }
    });
    if (open)
        emit(cur);
    if (lines == 0)
        emit(LineSpan(0, 0, 0));
    return lines;
}

/// Ceil of a 1/64 length to whole units.
int ceil64(long v) @safe pure nothrow @nogc => cast(int) ((v + 63) >> 6);

/// Round of a 1/64 length to whole units.
int round64(long v) @safe pure nothrow @nogc => cast(int) ((v + 32) >> 6);

// ── out: the scene ──────────────────────────────────────────────────────────

/// 0xRRGGBBAA.
alias Rgba = uint;

/// `rgba` with its alpha scaled by `a`/255.
Rgba withAlpha(Rgba c, uint a) @safe pure nothrow @nogc
    => (c & 0xFFFF_FF00) | ((c & 0xFF) * a / 255);

/// A rectangle in surface units.
struct Box
{
    int x, y, w, h;
}

/**
The seven ops, and why each is there:

$(TABLE
    $(TR $(TD `fill`) $(TD backgrounds, chips, thumbs: a box's colour is the only way
        a layout's rectangles become visible))
    $(TR $(TD `stroke`) $(TD borders inside a box, `width` units wide: separate from
        `fill` because a border must not cover content, and on cells it is a frame
        of box-drawing characters rather than a filled block))
    $(TR $(TD `line`) $(TD edges between rectangles (the diagram page) and grid
        lines a prototype paints itself; arbitrary endpoints, not a box))
    $(TR $(TD `text`) $(TD one $(B already broken) line at `size64`, its line box at
        (x, y) and its baseline `baseline64` below that top: the prototype owns the
        line breaks and the baseline (it computed them through `TextMeasure`), the
        host only shapes and draws))
    $(TR $(TD `pushClip`/`popClip`) $(TD scroll views and truncation: without them a
        scrolled list paints over its neighbours, which is a layout bug the viewer
        must not invent))
    $(TR $(TD `tag`) $(TD not painted: a node's id, border box, content box and gap,
        for the inspector's outlines, padding tints and hover hit test))
    $(TR $(TD `guide`) $(TD not painted: a line the inspector draws on demand —
        grid track edges, baselines))
)
*/
enum OpCode : ubyte { fill, stroke, line, text, pushClip, popClip, tag, guide }

/// What a `guide` marks.
enum GuideKind : ubyte { track, baseline, gap }

/// One scene op; which fields mean what depends on `op` (see the builders).
struct SceneOp
{
    OpCode op;
    GuideKind guide;
    bool ellipsis;          /// text: the run was cut; end it with "…"
    ushort width = 1;       /// stroke/line width, in units
    int x, y, w, h;         /// the box; a line's (x, y)–(w, h)
    Rgba rgba;
    int size64;             /// text: the em, 1/64 px
    int baseline64;         /// text: baseline below the line box's top, 1/64 px
    const(char)[] text;     /// text: valid until the next frame
    uint node = uint.max;   /// the prototype's node, for the inspector
    ulong id;               /// tag: the node's stable identity
    Box content;            /// tag: the content box (border box minus padding)
    int gap;                /// tag: the gap between children
}

/// The frame's scene: a growable list of ops, reused across frames.
struct Scene
{
    private SceneOp* ptr;
    private size_t len, cap;

    @disable this(this);

    ~this() @trusted pure nothrow @nogc
    {
        import core.memory : pureFree;
        pureFree(ptr);
    }

    void clear() @safe pure nothrow @nogc { len = 0; }
    size_t length() const @safe pure nothrow @nogc => len;

    const(SceneOp)[] ops() const @trusted pure nothrow @nogc return => ptr[0 .. len];

    void put(in SceneOp op) @trusted pure nothrow @nogc
    {
        import core.memory : pureRealloc;
        if (len == cap)
        {
            cap = cap ? cap * 2 : 1024;
            ptr = cast(SceneOp*) pureRealloc(ptr, cap * SceneOp.sizeof);
            assert(ptr !is null, "out of memory");
        }
        ptr[len++] = op;
    }

    void fill(Box b, Rgba c, uint node = uint.max) @safe pure nothrow @nogc
        => put(SceneOp(OpCode.fill, x: b.x, y: b.y, w: b.w, h: b.h, rgba: c, node: node));

    void stroke(Box b, Rgba c, ushort width = 1, uint node = uint.max) @safe pure nothrow @nogc
        => put(SceneOp(OpCode.stroke, width: width, x: b.x, y: b.y, w: b.w, h: b.h, rgba: c, node: node));

    void line(int x0, int y0, int x1, int y1, Rgba c, ushort width = 1) @safe pure nothrow @nogc
        => put(SceneOp(OpCode.line, width: width, x: x0, y: y0, w: x1, h: y1, rgba: c));

    void text(int x, int y, int baseline64, scope const(char)[] run, int size64, Rgba c,
        uint node = uint.max, bool ellipsis = false) @trusted pure nothrow @nogc
        => put(SceneOp(OpCode.text, ellipsis: ellipsis, x: x, y: y, rgba: c, size64: size64,
            baseline64: baseline64, text: cast(const(char)[]) run, node: node));

    void pushClip(Box b) @safe pure nothrow @nogc
        => put(SceneOp(OpCode.pushClip, x: b.x, y: b.y, w: b.w, h: b.h));

    void popClip() @safe pure nothrow @nogc => put(SceneOp(OpCode.popClip));

    void tag(uint node, ulong id, Box border, Box content, int gap) @safe pure nothrow @nogc
        => put(SceneOp(OpCode.tag, x: border.x, y: border.y, w: border.w, h: border.h, node: node,
            id: id, content: content, gap: gap));

    void guide(GuideKind k, int x0, int y0, int x1, int y1, uint node = uint.max) @safe pure nothrow @nogc
        => put(SceneOp(OpCode.guide, guide: k, x: x0, y: y0, w: x1, h: y1, node: node));
}

/// A prototype's page, as the viewer lists it.
struct PageInfo
{
    string name;        /// what `--page` takes
    string title;       /// shown in the HUD
    Unit[] units;       /// the units it can be laid out in (`px` first when it has a GUI form)
}

/// What a frame reports back.
struct FrameReport
{
    bool animating;     /// ask for another frame (an animation is running)
    uint nodes;         /// the frame's element count
    long buildNs, layoutNs, paintNs; /// where the frame's time went
}

// ── tests ───────────────────────────────────────────────────────────────────

version (unittest)
{
    // 10 units (/64: 640) a code point, spaces 5: a stand-in proportional font.
    private int fakeAdvance(const(void)*, scope const(char)[] run, int size64) @safe pure nothrow @nogc
    {
        int w;
        for (size_t i; i < run.length; i = nextCodePoint(run, i))
            w += run[i] == ' ' ? 320 : run[i] == 'i' ? 256 : 640;
        return w * size64 / (16 * 64);
    }

    private enum TextMeasure fake = TextMeasure(null, &fakeAdvance, null);
}

@("waist.wrapLines.wordsGreedy")
@safe pure nothrow @nogc
unittest
{
    // "aaa bb cccc" at 16 px: 30 + 5 + 20 + 5 + 40 = 100 px.
    assert(maxContent64(fake, "aaa bb cccc", 16 * 64) == 100 * 64);
    assert(minContent64(fake, "aaa bb cccc", 16 * 64, true) == 40 * 64);
    assert(minContent64(fake, "aaa bb cccc", 16 * 64, false) == 10 * 64);
    int[3] widths;
    int n;
    const lines = wrapLines(fake, "aaa bb cccc", 16 * 64, 60 * 64, (LineSpan l) {
        widths[n++] = l.width64 / 64;
    });
    assert(lines == 2 && widths[0] == 55 && widths[1] == 40);
    assert(wrapLines(fake, "aaa bb cccc", 16 * 64, 100 * 64) == 1);
    assert(wrapLines(fake, "aaa bb cccc", 16 * 64, 99 * 64) == 2);
}

@("waist.wrapLines.overlongWord")
@safe pure nothrow @nogc
unittest
{
    // A 6-letter word in 30 px: 30 + 30; " x" (5 + 10) does not join "def".
    LineSpan[4] got;
    int n;
    assert(wrapLines(fake, "abcdef x", 16 * 64, 30 * 64, (LineSpan l) { got[n++] = l; }) == 3);
    assert(got[0] == LineSpan(0, 3, 30 * 64) && got[1] == LineSpan(3, 6, 30 * 64));
    assert(got[2] == LineSpan(7, 8, 10 * 64));
    // In 55 px: "abcde", then "fgh x" (30 + 5 + 10): the last piece takes the next word.
    n = 0;
    assert(wrapLines(fake, "abcdefgh x", 16 * 64, 55 * 64, (LineSpan l) { got[n++] = l; }) == 2);
    assert(got[0] == LineSpan(0, 5, 50 * 64) && got[1] == LineSpan(5, 10, 45 * 64));
    assert(lineWidth64(fake, "abcdefgh x"[5 .. 10], 16 * 64) == got[1].width64);
    assert(wrapLines(fake, "", 16 * 64, 25 * 64) == 1);
}

@("waist.eachWord.penMatchesLineWidth")
@safe pure nothrow @nogc
unittest
{
    int last, lastW;
    eachWord(fake, "aaa  bb cccc", 16 * 64, (scope const(char)[] w, int pen) {
        last = pen;
        lastW = fake.advance64(w, 16 * 64);
    });
    assert(last + lastW == lineWidth64(fake, "aaa  bb cccc", 16 * 64));
}

@("waist.quantise")
@safe pure nothrow @nogc
unittest
{
    TextMeasure m;
    assert(m.quantise(18 * 64 + 7) == 18 * 64);
    assert(m.quantise(18 * 64 + 9) == 18 * 64 + 16);
    assert(m.quantise(0) == 16);
}
