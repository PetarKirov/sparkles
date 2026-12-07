/++
Proportional meters/bars with eighth-cell precision (`█▉▊▋▌▍▎▏`), plus a
`done/total` $(LREF ProgressBar) composing one with a counter — the determinate
counterpart of `ui/progress.d`'s spinner line.

Pure producers into any output range (`@nogc` with a `SharedBuffer`); an ASCII
fallback charset is provided for non-UTF-8 terminals (`TermCaps.unicode`).
+/
module sparkles.ui.components.meter;

/// The partial-cell glyphs, indexed by eighths (index 0 unused).
private static immutable string[8] eighthBlocks = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"];

/// The bar charset: `full` for whole cells, `empty` for the remainder;
/// `subCell` draws the fractional final cell with the `▏▎▍▌▋▊▉` eighth blocks
/// (off in the ASCII fallback, which has no partial glyphs).
struct MeterGlyphs
{
    string full = "█";
    string empty = " ";
    bool subCell = true;
}

/// The charset for a terminal's unicode capability: `#`/`-` cells (no
/// sub-cell precision) when `unicode` is false.
MeterGlyphs meterGlyphs(bool unicode) @safe pure nothrow @nogc
{
    if (unicode)
        return MeterGlyphs.init;
    return MeterGlyphs(full: "#", empty: "-", subCell: false);
}

/// Write a `width`-cell bar filled to `fraction` (clamped to [0, 1]): whole
/// cells in `full`, one eighth-precision partial cell, `empty` padding out to
/// exactly `width` cells.
void writeMeter(Writer)(
    ref Writer w, double fraction, size_t width,
    in MeterGlyphs glyphs = MeterGlyphs.init)
{
    import std.range.primitives : put;
    import sparkles.ui.components.meter_model : meterFill;

    // The fill *rule* — clamping, rounding, the carry, the exact padding — is
    // the model's; this only picks a glyph per counted cell.
    const fill = meterFill(fraction, width, glyphs.subCell);

    foreach (_; 0 .. fill.full)
        put(w, glyphs.full);
    if (fill.eighth)
        put(w, eighthBlocks[fill.eighth]);
    foreach (_; 0 .. fill.empty)
        put(w, glyphs.empty);
}

/// A `value`-of-`max` bar (an empty bar when `max == 0`).
void writeMeter(Writer)(
    ref Writer w, size_t value, size_t max, size_t width,
    in MeterGlyphs glyphs = MeterGlyphs.init)
{
    writeMeter(w, max == 0 ? 0.0 : cast(double) value / cast(double) max,
        width, glyphs);
}

/// A determinate progress bar: `████▌     12/40` — a meter plus the counter,
/// with `done` right-justified in `total`'s digit width. Renders into any
/// output range via `toString` (the `ProgressLine` pattern), so it stays
/// `@nogc`-testable and terminal-free.
struct ProgressBar
{
    size_t done;      /// Completed units.
    size_t total;     /// Total units.
    size_t barWidth = 20; /// Meter width in cells.
    MeterGlyphs glyphs;

    void toString(Writer)(ref Writer w) const
    {
        import std.range.primitives : put;
        import sparkles.base.buffer : SharedBuffer, checkToString;
        import sparkles.base.text.width : TextAlign, alignField;
        import sparkles.base.text.writers : writeInteger;

        writeMeter(w, done, total, barWidth, glyphs);
        put(w, ' ');

        SharedBuffer!(char, 20) doneBuf;
        writeInteger(doneBuf, done);
        SharedBuffer!(char, 20) totalBuf;
        writeInteger(totalBuf, total);
        alignField(w, doneBuf[], totalBuf.length, TextAlign.right);
        put(w, '/');
        put(w, totalBuf[]);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

@("meter.fractions")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    checkWriter!((ref b) => writeMeter(b, 0.0, 4))("    ");
    checkWriter!((ref b) => writeMeter(b, 1.0, 4))("████");
    checkWriter!((ref b) => writeMeter(b, 0.5, 4))("██  ");
    checkWriter!((ref b) => writeMeter(b, 2.0, 4))("████");  // clamped
    checkWriter!((ref b) => writeMeter(b, -1.0, 4))("    "); // clamped
}

@("meter.eighthPrecision")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    // 0.4375 * 4 cells = 1.75 cells -> one full block + a 6/8 block + padding.
    checkWriter!((ref b) => writeMeter(b, 0.4375, 4))("█▊  ");
    // A remainder that rounds to 8/8 carries into a full block.
    checkWriter!((ref b) => writeMeter(b, 0.999, 4))("████");
}

@("meter.countsAndAscii")
@safe pure nothrow @nogc unittest
{
    import sparkles.base.buffer : checkWriter;

    checkWriter!((ref b) => writeMeter(b, 3, 4, 8))("██████  ");
    checkWriter!((ref b) => writeMeter(b, 0, 0, 4))("    "); // max == 0 -> empty, no division
    checkWriter!((ref b) => writeMeter(b, 3, 4, 8, meterGlyphs(false)))("######--");
    checkWriter!((ref b) => writeMeter(b, 1, 1, 4, meterGlyphs(false)))("####");
}

@("meter.progressBar")
@safe unittest
{
    import sparkles.base.buffer : SharedBuffer, checkToString;

    checkToString(ProgressBar(done: 5, total: 40, barWidth: 8), "█         5/40");
    checkToString(ProgressBar(done: 40, total: 40, barWidth: 8), "████████ 40/40");
}

/// `writeMeter` as a value: `meter(fraction, width)`, `meter(done, total, width)`.
mixin(imported!"sparkles.base.text.value_form".valueForm!("writeMeter", "meter"));
