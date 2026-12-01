/**
Q2: lengths evaluated by layout, Utopia-style type and space scales, and the
integer rounding rules.

A `Len` is plain data: fixed, or fluid — `clamp(min, intercept + slope·w,
max)` between `fromW` and `toW` — against a basis width (the surface, or the
nearest query container), or a theme token (a type step, a space token, a
space pair) that the theme turns into a fluid length. Values are fixed point,
1/64 of a unit (a browser's LayoutUnit), so resolution is integer-only and
identical on every compiler; the unit is a pixel on a GUI and a cell on a
terminal.
*/
module fluid;

@safe pure nothrow @nogc:

/// Fixed-point scale: 64 sub-units per pixel (or cell).
enum int lu = 64;

enum Basis : ubyte
{
    surface,   /// the window / terminal width (known at build)
    container, /// the nearest `container: true` ancestor's border-box width (known at layout)
}

enum LenKind : ubyte { none, fixed, fluid, step, space, linear /* Round 2: unclamped */ }

/// A length a layout resolves against the width it receives.
struct Len
{
    LenKind kind;
    Basis basis;
    byte a, b;          // step index; space token pair (from → to)
    int min64, max64;   // fixed: min64; fluid: the two ends, ×64
    int fromW, toW;     // fluid: basis widths (units) where it starts and stops changing

@safe pure nothrow @nogc:

    bool isSet() const => kind != LenKind.none;
    bool dependsOnContainer() const => kind != LenKind.none && kind != LenKind.fixed && basis == Basis.container;

    /// Round 1: ×64 in an `int`: ±33 554 431 px; beyond that it saturates (it wrapped to negative).
    static Len px(int v) => Len(LenKind.fixed, Basis.surface, 0, 0, sat64(cast(long) v * lu), sat64(cast(long) v * lu));
    static Len px64(int v64) => Len(LenKind.fixed, Basis.surface, 0, 0, v64, v64);
    /// `clamp(minV, …, maxV)` going linearly from `minV` at basis `fromW` to `maxV` at `toW`.
    static Len fluid(double minV, double maxV, int fromW, int toW, Basis basis = Basis.surface)
        => Len(LenKind.fluid, basis, 0, 0, toLu(minV), toLu(maxV), fromW, toW);
    /// Round 2: the same line, not clamped: it extrapolates beyond `fromW`…`toW` (CSS `calc()` of a
    /// viewport or container unit, as Utopia writes its steps); `min64`/`max64` already ×64.
    static Len linear64(int min64, int max64, int fromW, int toW, Basis basis = Basis.surface)
        => Len(LenKind.linear, basis, 0, 0, min64, max64, fromW, toW);
}

/// Utopia type step `i` (−2 … 5) of the theme's scale: `ui.text(size: step(2))`.
Len step(int i, Basis basis = Basis.surface) => Len(LenKind.step, basis, cast(byte) i);

/// Utopia space tokens.
enum Space : byte { xs3, xs2, xs, s, m, l, xl, xl2, xl3 }

/// A space token (`space(Space.s)`) or a fluid pair (`space(Space.s, Space.l)`: "s-l").
Len space(Space from, Space to, Basis basis = Basis.surface) => Len(LenKind.space, basis, from, to);
/// ditto
Len space(Space t, Basis basis = Basis.surface) => Len(LenKind.space, basis, t, t);

int toLu(double v)
{
    const x = v * lu + (v >= 0 ? 0.5 : -0.5);
    return x >= int.max ? int.max : x <= int.min ? int.min : cast(int) x;
}

/// Round 1: saturating narrowing of a ×64 value.
int sat64(long v) => v > int.max ? int.max : v < int.min ? int.min : cast(int) v;

/// `a / b` rounded half away from zero (b > 0).
long divRoundL(long a, long b) => a >= 0 ? (a + b / 2) / b : -((-a + b / 2) / b);

/// The value (×64) of a fluid length at basis width `w`.
/// Round 1: `fromW == toW` is a step at that width (it returned `min64`
/// everywhere); `toW < fromW` is the same step at `toW`; a descending pair
/// (`min64 > max64`) is a length that shrinks as the basis grows. Wide maths.
int lerp64(int min64, int max64, int fromW, int toW, int w)
{
    if (toW <= fromW)
        return w >= toW ? max64 : min64;
    if (w <= fromW)
        return min64;
    if (w >= toW)
        return max64;
    return sat64(min64 + divRoundL((cast(long) max64 - min64) * (cast(long) w - fromW), cast(long) toW - fromW));
}

// ── the theme: Utopia scales ────────────────────────────────────────────────

enum Backend : ubyte { terminal, gui }

/// https://utopia.fyi: step i = base · ratio^i, base and ratio each between a
/// min and a max viewport width.
struct TypeScale
{
    int minW = 320, maxW = 1240;
    double minBase = 16, maxBase = 20;
    double minRatio = 1.2, maxRatio = 1.25;
}

/// Utopia's space multipliers of step 0: 3xs … 3xl.
immutable double[9] spaceMult = [0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4, 6];

/// The tokens a theme provides (`AUT16`'s context, read through `ui.theme`).
struct Theme
{
    Backend backend;
    int minW, maxW;
    int[8] typeMin, typeMax;   // steps −2 … 5, ×64
    int[9] spaceMin, spaceMax; // 3xs … 3xl, ×64
    /// Quantum (×64) a resolved text size snaps to; 0 keeps 1/64 (no quantisation).
    int fontQuantum = lu / 4;

    /// The fluid length a token stands for.
    Len token(in Len t) const @safe pure nothrow @nogc
    {
        final switch (t.kind)
        {
            case LenKind.none, LenKind.fixed, LenKind.fluid, LenKind.linear:
                return t;
            case LenKind.step:
                const i = t.a + 2 < 0 ? 0 : t.a + 2 > 7 ? 7 : t.a + 2; // Round 1: steps beyond the scale clamp to its ends
                return Len(LenKind.fluid, t.basis, 0, 0, typeMin[i], typeMax[i], minW, maxW);
            case LenKind.space:
                const a = t.a < 0 ? 0 : t.a > 8 ? 8 : t.a, b = t.b < 0 ? 0 : t.b > 8 ? 8 : t.b;
                return Len(LenKind.fluid, t.basis, 0, 0, spaceMin[a], spaceMax[b], minW, maxW);
        }
    }
}

/// A theme from a Utopia scale. Space sizes are whole units, as Utopia rounds them.
Theme utopia(Backend backend, TypeScale ts)
{
    Theme t;
    t.backend = backend;
    t.minW = ts.minW;
    t.maxW = ts.maxW;
    foreach (i; 0 .. 8)
    {
        const e = i - 2;
        t.typeMin[i] = toLu(ts.minBase * pow(ts.minRatio, e));
        t.typeMax[i] = toLu(ts.maxBase * pow(ts.maxRatio, e));
    }
    foreach (i; 0 .. 9)
    {
        t.spaceMin[i] = cast(int) divRoundL(cast(long) toLu(ts.minBase * spaceMult[i]), lu) * lu;
        t.spaceMax[i] = cast(int) divRoundL(cast(long) toLu(ts.maxBase * spaceMult[i]), lu) * lu;
    }
    return t;
}

/// The default GUI theme: Utopia's 320 → 1240 px, 16 → 20 px, ×1.2 → ×1.25.
Theme guiTheme() => utopia(Backend.gui, TypeScale.init);

/// A terminal theme: a fixed font (fluid type is a no-op), space in cells,
/// fluid between 40 and 200 columns; resolved space rounds to whole cells.
Theme terminalTheme() => utopia(Backend.terminal, TypeScale(40, 200, 1, 1, 1, 1));

private double pow(double b, int e)
{
    double r = 1;
    foreach (_; 0 .. (e < 0 ? -e : e))
        r *= b;
    return e < 0 ? 1 / r : r;
}

/// Resolves `l` (×64) at basis `w` under `theme` (tokens need one).
int resolve64(in Len l, int w, scope const(Theme)* theme)
{
    final switch (l.kind)
    {
        case LenKind.none: return 0;
        case LenKind.fixed: return l.min64;
        case LenKind.fluid: return lerp64(l.min64, l.max64, l.fromW, l.toW, w);
        case LenKind.linear: // Round 2
            return l.toW == l.fromW ? l.min64
                : sat64(l.min64 + divRoundL((cast(long) l.max64 - l.min64) * (cast(long) w - l.fromW), cast(long) l.toW - l.fromW));
        case LenKind.step, LenKind.space:
            assert(theme !is null, "a theme token needs a theme");
            const f = theme.token(l);
            return lerp64(f.min64, f.max64, f.fromW, f.toW, w);
    }
}

/// Whole units, half up.
int roundLu(long v64) => cast(int) divRoundL(v64, lu);

/// Snaps `v64` to `quantum` (×64); 0 leaves it.
int quantise(int v64, int quantum) => quantum <= 0 ? v64 : cast(int) divRoundL(v64, quantum) * quantum;

// ── integer rounding of fractional track sizes ──────────────────────────────

/**
Cumulative-edge rounding (what Taffy and browsers do): edge k is the rounded
exact prefix sum, a size the difference of two rounded edges. Every edge is
within ½ unit of exact, every size is the floor or ceiling of exact ± 1, and
the total is the rounded exact total.
*/
void roundEdges(scope const(long)[] sizes64, scope int[] outSizes)
{
    long exact;
    int prev;
    foreach (i, s; sizes64)
    {
        exact += s;
        const e = roundLu(exact);
        outSizes[i] = e - prev;
        prev = e;
    }
}

/**
Largest-remainder (Hamilton) rounding: every size floored, the units left
over go to the largest fractional parts (ties to the lower index). Each size
is the floor or ceiling of exact and the total is exact — but edges are not
bounded (they can drift by up to n/2) and a size can shrink when the total
grows (the Alabama paradox).
*/
void roundLargestRemainder(scope const(long)[] sizes64, scope int[] outSizes)
{
    long exact;
    int floors;
    foreach (i, s; sizes64)
    {
        exact += s;
        outSizes[i] = cast(int) (s / lu);
        floors += outSizes[i];
    }
    int left = roundLu(exact) - floors;
    while (left-- > 0)
    {
        size_t best = size_t.max;
        long bestFrac = -1;
        foreach (i, s; sizes64)
        {
            const frac = s - cast(long) outSizes[i] * lu; // still un-granted: < lu
            if (frac > bestFrac && frac < lu)
            {
                best = i;
                bestFrac = frac;
            }
        }
        if (best == size_t.max)
            break;
        outSizes[best]++;
    }
}

enum Rounding : ubyte { edges, largestRemainder }

void roundSizes(Rounding r, scope const(long)[] sizes64, scope int[] outSizes)
{
    if (r == Rounding.edges)
        roundEdges(sizes64, outSizes);
    else
        roundLargestRemainder(sizes64, outSizes);
}

@("q2.fluid.lerpAndUtopia")
unittest
{
    assert(lerp64(16 * lu, 20 * lu, 320, 1240, 320) == 16 * lu);
    assert(lerp64(16 * lu, 20 * lu, 320, 1240, 1240) == 20 * lu);
    assert(lerp64(16 * lu, 20 * lu, 320, 1240, 780) == 18 * lu);
    assert(lerp64(16 * lu, 20 * lu, 320, 1240, 2000) == 20 * lu);
    const t = guiTheme();
    // step 2: 16·1.2² = 23.04 at 320, 20·1.25² = 31.25 at 1240
    assert(t.typeMin[4] == toLu(23.04) && t.typeMax[4] == toLu(31.25));
    // space "s-l": 16 → 40 px
    assert(resolve64(space(Space.s, Space.l), 320, &t) == 16 * lu);
    assert(resolve64(space(Space.s, Space.l), 1240, &t) == 40 * lu);
    const term = terminalTheme();
    assert(roundLu(resolve64(space(Space.s, Space.l), 40, &term)) == 1);
    assert(roundLu(resolve64(space(Space.s, Space.l), 200, &term)) == 2);
}

@("q2.fluid.rounding.edgesVsLargestRemainder")
unittest
{
    // fractions .4 ×5 then .6 ×5: exact total 15
    long[10] s;
    foreach (i; 0 .. 5)
        s[i] = lu + lu * 2 / 5;
    foreach (i; 5 .. 10)
        s[i] = lu + lu * 3 / 5;
    int[10] e, h;
    roundEdges(s[], e[]);
    roundLargestRemainder(s[], h[]);
    int te, th;
    foreach (i; 0 .. 10)
    {
        te += e[i];
        th += h[i];
    }
    assert(te == 15 && th == 15, "both keep the total");
    // edge 5 is exact 7.0 — wait: 5 × 1.4 = 7.0; LRM gives 5 there, 2 off
    int pe, ph;
    foreach (i; 0 .. 5)
    {
        pe += e[i];
        ph += h[i];
    }
    assert(pe == 7, "edges stay within ½ of exact");
    assert(ph == 5, "largest remainder drifts the middle edge by 2");
}
