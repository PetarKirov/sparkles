/**
Shaping one grapheme cluster, behind a narrow interface: an opaque shaper,
and glyphs with their advances and offsets already in pixels.

The module imports nothing at its top level, and its functions import the
engine only inside their bodies, which only the font library's own build
compiles. A consumer that names these functions therefore never analyses the
engine's modules in its own build. A renderer whose build holds ImportC
modules needs that: analysing the engine there made the frontend list a
`ModuleInfo` for an ImportC module, which never has one, and the link failed.
(Even importing `sparkles.font.errors` here does that to the Vulkan
renderer's test build, so a `FontError` crosses type-erased.)
*/
module sparkles.font.cluster_shaping;

/// The most glyphs one call shapes a cluster to: `shapeCluster` writes at
/// most this many, and a cluster needing more is refused whole.
enum size_t maxClusterGlyphs = 64;

/// What became of a `shapeCluster` call.
enum ClusterShapeStatus : ubyte
{
    shaped,        /// glyphs written
    /// The text shapes to more glyphs than the output holds (or than
    /// `maxClusterGlyphs`): nothing is written, and shaping less of it at a
    /// time, between grapheme clusters, recovers.
    tooManyGlyphs,
    failed,        /// no shaper, no text, a bad size, or the engine failed
}

/// Automatic script guessing, with an optional direction resolved by UAX #9.
enum ClusterDirection : ubyte { automatic, ltr, rtl }

/// A shaper of one face, made by `openClusterShaper`.
struct ClusterShaper;

/// One glyph of a shaped cluster, in pixels at the size the caller named.
struct ClusterGlyph
{
    uint glyph;     /// the face's glyph id; 0 when the face has none
    double advance; /// pixels to the next glyph's pen
    double xOffset; /// pixels right of this glyph's pen
    double yOffset; /// pixels up from the baseline
    uint cluster; /// source UTF-8 byte offset, retained for glyph inspection
    uint flags; /// shaping safety flags of the rendered glyph
}

/**
A shaper for `instance` (a `sparkles.font.Instance`, which must outlive
it), or null when the engine cannot shape — not linked, an incompatible
HarfBuzz, or no memory.
*/
ClusterShaper* openClusterShaper(const(void)* instance) @system nothrow @nogc
{
    import core.lifetime : emplace;
    import core.stdc.stdlib : malloc;
    import sparkles.font.errors : FontError;
    import sparkles.font.instance : Instance;
    import sparkles.font.shaping : Shaper;

    if (instance is null)
        return null;
    auto memory = () @trusted { return malloc(Shaper.sizeof); }();
    if (memory is null)
        return null;
    // The one place the type-erased instance is taken on trust.
    auto shaper = () @trusted {
        return emplace(cast(Shaper*) memory, *cast(const(Instance)*) instance);
    }();
    if (shaper.status != FontError.init)
    {
        closeClusterShaper(cast(ClusterShaper*) memory);
        return null;
    }
    return cast(ClusterShaper*) memory;
}

/// Reuses a shaper's objects and scratch for another instance of the same
/// borrowed file/member. False leaves it unchanged; storage identity is exact.
bool reinstanceClusterShaper(ClusterShaper* shaper, const(void)* instance) @system nothrow @nogc
{
    import sparkles.font.instance : Instance;
    import sparkles.font.shaping : Shaper;

    return shaper !is null && instance !is null
        && (cast(Shaper*)shaper).reinstance(*cast(const(Instance)*)instance);
}

/**
Shapes the UTF-8 cluster `text` with `shaper` at `ppemNumerator /
ppemDenominator` pixels per em into `glyphs`: how many it wrote, or 0 when
shaping failed or `glyphs` is too short. `status`, when given, says which.
`error`, when given, is a `sparkles.font.errors.FontError*` (type-erased,
as `openClusterShaper`'s instance is), set to the engine's own error for a
call that `failed` in it (a face whose tables the shaper cannot read, say),
and to `FontError.init` otherwise.
*/
size_t shapeCluster(ClusterShaper* shaper, scope const(char)[] text, ulong ppemNumerator,
    ulong ppemDenominator, scope ClusterGlyph[] glyphs,
    ClusterDirection direction = ClusterDirection.automatic, ClusterShapeStatus* status = null,
    void* error = null) @system nothrow @nogc
{
    import sparkles.base.text.layout_units : I128, Rational, U128;
    import sparkles.font.shaping : engineScript, SegmentProperties, ShapedGlyph, ShapeRequest, Shaper, ShapingDirection, SourceSpan;
    import sparkles.font.errors : FontError, FontErrorKind, FontLimit, Tag;
    import sparkles.base.text.utf : decodeToken;
    import sparkles.base.text.unicode_tables : script, Script;
    import sparkles.font.units : Ppem, toPixels;

    ClusterShapeStatus ignored;
    if (status is null)
        status = &ignored;
    *status = ClusterShapeStatus.failed;
    FontError ignoredError;
    // The caller's `FontError`, taken on trust as the instance is.
    auto cause = error is null ? &ignoredError : cast(FontError*) error;
    *cause = FontError.init;
    if (shaper is null || text.length == 0)
        return 0;
    const ppem = Ppem.fromRational(Rational(I128(U128(ppemNumerator, 0)), U128(ppemDenominator, 0)));
    if (ppem.hasError)
        return 0;
    ShapedGlyph[maxClusterGlyphs] shaped;
    SourceSpan[maxClusterGlyphs] spans;
    if (glyphs.length > shaped.length)
        glyphs = glyphs[0 .. shaped.length];
    SegmentProperties properties;
    if (direction != ClusterDirection.automatic)
    {
        properties.direction = direction == ClusterDirection.rtl
            ? ShapingDirection.rightToLeft : ShapingDirection.leftToRight;
        properties.script = Tag("Zyyy");
        auto remaining = text;
        while (remaining.length)
        {
            const decoded = decodeToken(remaining);
            if (!decoded.result.consumed) break;
            const cp = decoded.token.scalar;
            if (script(cp) != Script.Zyyy && script(cp) != Script.Zinh && script(cp) != Script.Zzzz)
            {
                properties.script = Tag(engineScript(cp));
                break;
            }
            remaining = remaining[decoded.result.consumed .. $];
        }
    }
    const result = (cast(Shaper*) shaper).shape(ShapeRequest(text, 0, text.length, properties,
        direction != ClusterDirection.automatic, null, true, true), shaped[0 .. glyphs.length], spans[], null, null);
    if (result.hasError)
    {
        if (result.error.kind == FontErrorKind.limitExceeded && result.error.limit == FontLimit.callerStorage)
            *status = ClusterShapeStatus.tooManyGlyphs;
        else
            *cause = result.error;
        return 0;
    }
    *status = ClusterShapeStatus.shaped;
    foreach (i, g; shaped[0 .. result.value.glyphCount])
        glyphs[i] = ClusterGlyph(g.glyphId, toPixels(g.xAdvance, ppem.value), toPixels(g.xOffset, ppem.value),
            toPixels(g.yOffset, ppem.value), g.cluster, g.flags);
    return result.value.glyphCount;
}

/**
Whether shaping hides `cp`: a default-ignorable scalar, as HarfBuzz 14.6.0
lists them (`hb_unicode_funcs_t::is_default_ignorable`), which the shaper
draws as nothing, at no advance, whether or not the face maps it: joiners
(U+200C, U+200D, U+2060), bidi controls, variation selectors, tags, the
soft hyphen, invisible operators, U+FEFF and the like.

The one coverage policy for scalars that show no ink: a face need not map
one to draw a run that holds it, and it stays in the run's shaping input (a
joiner still joins, a selector still selects). Text layout's coverage
(`sparkles:text-layout`) and the Vulkan painter's (`sparkles:ui-vulkan`)
both read it, so a run measured whole is drawn whole.
*/
bool hiddenByShaping(dchar cp) @safe pure nothrow @nogc
{
    if (cp <= 0xFFFF)
        switch (cp >> 8)
        {
            case 0x00: return cp == 0x00AD;
            case 0x03: return cp == 0x034F;
            case 0x06: return cp == 0x061C;
            case 0x17: return cp >= 0x17B4 && cp <= 0x17B5;
            case 0x18: return cp >= 0x180B && cp <= 0x180F;
            case 0x20: return cp >= 0x200B && cp <= 0x200F || cp >= 0x202A && cp <= 0x202E
                || cp >= 0x2060 && cp <= 0x206F;
            case 0xFE: return cp >= 0xFE00 && cp <= 0xFE0F || cp == 0xFEFF;
            case 0xFF: return cp >= 0xFFF0 && cp <= 0xFFF8;
            default: return false;
        }
    return cp >= 0x1D173 && cp <= 0x1D17A || cp >= 0xE0000 && cp <= 0xE0FFF;
}

/// Destroys a shaper `openClusterShaper` made; null is ignored.
void closeClusterShaper(ClusterShaper* shaper) @system nothrow @nogc
{
    import core.stdc.stdlib : free;
    import sparkles.font.shaping : Shaper;

    if (shaper is null)
        return;
    () @trusted {
        (cast(Shaper*) shaper).__xdtor();
        free(shaper);
    }();
}
