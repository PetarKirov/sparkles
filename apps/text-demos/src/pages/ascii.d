/**
Variable Typographic ASCII (pretext `pages/demos/variable-typographic-ascii.ts`
and `.html`): one particle-and-attractor brightness field drawn three ways,
side by side — the glowing source canvas, proportional serif art whose every
cell picks a glyph by ink and width from three weights in two slants, and
plain monospace ASCII.

Where pretext measures each palette glyph's width with a DOM-free `prepare`
and its ink by drawing it on a 28 × 28 canvas, this page measures widths
with `sparkles:text-layout` and rasterizes ink with `sparkles:font` itself,
both at the exact variable-font instance the glyph is drawn in (Noto Serif
at `wght` 300/500/800, roman and true italic). Pretext rebuilds each row as
`innerHTML` every frame; here each row's glyphs are placed by their measured
advances and drawn one call each.

Panels are 440 + 2 · 14 px wide, 28 rows of 16 px, wrapping as the page's
flexbox does; the simulation runs in 60 fps steps from elapsed time.
*/
module pages.ascii;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : floor;

import sparkles.font : charMap, Face, instance, InstanceSize, openFace, Ppem;
import sparkles.font.cluster_shaping : ClusterDirection;
import sparkles.input : Event, match, WheelEvent;
import sparkles.shaders : vec4;
import sparkles.text_layout;
import sparkles.ui.image : ImageHandle;

import kit;
import pages.ascii_model;

private enum title = "Variable Typographic ASCII";
private enum subtitle = "Proportional font (Noto Serif) rendered at 3 font-weights × normal/italic — each variant "
    ~ "measured by sparkles:text-layout for precise width and inked by sparkles:font's own rasterizer. "
    ~ "A shared particle-and-attractor brightness field drives all three panels, then characters are chosen "
    ~ "by brightness AND width to preserve the shape in proportional type.";
private immutable string[3] labels = ["SOURCE FIELD", "PROPORTIONAL × 3 WEIGHTS × ITALIC", "MONOSPACE × SINGLE WEIGHT"];

private enum panelGap = 28.0, artW = targetRowW, artH = rows * lineHeight;
private enum boxW = artW + artPadding * 2, boxH = artH + artPadding * 2;

// Every ASCII character as a one-character slice, for drawing glyph by glyph.
private immutable string ascii = () {
    char[128] a;
    foreach (i; 0 .. 128)
        a[i] = cast(char) i;
    return a.idup;
}();

final class Ascii : Page
{
    private Simulation* sim_;
    private PaletteEntry[] palette_;
    private Cell[256] lut_;
    private bool ready_;
    private ubyte[] rgba_;
    private ImageHandle image_;
    private Paragraph subtitle_;
    private PageScroll scroll; // one `SCV14` axis, in pixels
    private double scroll_ = 0; // where this frame is drawn from
    private PropGlyph[cols][rows] glyphs_;
    private size_t[rows] counts_;
    private float[rows] widths_;
    private char[cols][rows] mono_;
    private float monoWidth_ = 0;
    private double paletteMillis_ = 0, simMicros_ = 0, rowMicros_ = 0, drawMicros_ = 0;
    private size_t drawn_;

    string name() => title;
    string blurb() => "Particle-driven ASCII art: measured proportional glyphs in 3 weights × italic vs monospace.";
    string credit() => "Pretext demo by Maxwell Ingham (@somnai_dreams)";

    private static Style serif(ubyte variant) => Style(Family.serif, fontSize, variantWeight(variant),
        variantItalic(variant));
    private static Style monoStyle() => Style(Family.mono, fontSize, 400);

    /**
    The palette (`variable-typographic-ascii.ts:90-112`): every charset glyph
    in each variant, its width from text-layout and its ink from our own
    rasterizer at the variant's instance.
    */
    private void buildPalette(Kit kit)
    {
        const t0 = MonoTime.currTime;
        const ppem = Ppem.fromInteger(fontSize).value;
        InkScratch scratch;
        foreach (ubyte v; 0 .. 6)
        {
            const st = serif(v);
            const id = kit.font(st).stack.primary;
            const ff = &kit.engine.face(id);
            auto face = openFace(ff.bytes, ff.index);
            if (face.hasError)
                continue;
            auto inst = instance(face.value, InstanceSize.pixels(ppem), ff.coordinates);
            auto cmap = charMap(face.value);
            if (inst.hasError || cmap.hasError)
                continue;
            foreach (ch; charset[1 .. $])
            {
                const width = kit.width(ascii[ch .. ch + 1], st);
                if (width <= 0)
                    continue;
                const ink = glyphBrightness(inst.value, cmap.value.glyph(ch), ppem, scratch);
                if (ink != ink)
                    continue;
                palette_ ~= PaletteEntry(ch, v, width, ink);
            }
        }
        normalizePalette(palette_);
        // A dark cell is a space in the row's own face: the serif at 400, roman.
        lut_ = buildLookup(palette_, kit.width(" ", Style(Family.serif, fontSize, 400)));
        monoWidth_ = kit.width(monoRamp[$ - 1 .. $], monoStyle) * cols;
        paletteMillis_ = (MonoTime.currTime - t0).total!"usecs" / 1000.0;
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
        {
            sim_ = new Simulation;
            sim_.reset(0x5eed);
            buildPalette(kit);
            kit.prepare(subtitle_, subtitle, Style(Family.sans, 13));
            rgba_ = new ubyte[canvasW * canvasH * 4];
            sim_.sourceRgba(rgba_);
            image_ = kit.addImage(rgba_, canvasW, canvasH);
            ready_ = true;
        }
        f.animating = true;

        // The simulation, in 60 fps steps.
        const ts = MonoTime.currTime;
        if (sim_.advance(f.dt) > 0)
        {
            sim_.sourceRgba(rgba_);
            kit.replaceImage(image_, rgba_, canvasW, canvasH);
        }
        simMicros_ = ema(simMicros_, (MonoTime.currTime - ts).total!"nsecs" / 1000.0);

        // Rows: field → brightness byte → lookup → glyph positions.
        const t0 = MonoTime.currTime;
        foreach (r; 0 .. rows)
            counts_[r] = layoutRow(*sim_, lut_, r, glyphs_[r][], mono_[r][], widths_[r]);
        const rowUs = (MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        f.layoutMicros += rowUs;
        rowMicros_ = ema(rowMicros_, rowUs);

        background(f);
        const white = rgb(0xffffff);
        scroll_ = scroll.begin(f);
        double y = f.y + 32 - scroll_;
        kit.textCentred(title, Style(Family.sans, 24, 600), f.x + f.width / 2,
            kit.baselineIn(y, 24 * 1.3, Style(Family.sans, 24, 600)), fade(white, 0.9f));
        y += 24 * 1.3 + 6;
        const subW = min(720.0, f.width - 40);
        LineRange line;
        for (Cursor at; nextLine(subtitle_, cast(float) subW, at, line); at = line.end)
        {
            kit.drawLine(subtitle_, line, cast(float) (f.x + (f.width - line.width) / 2),
                kit.baselineIn(y, 13 * 1.5, Style(Family.sans, 13)), fade(white, 0.3f));
            y += 13 * 1.5;
        }
        y += 28;

        // The panels: a wrapping, centred flex row.
        const avail = f.width - 40;
        const panelW = min(boxW, avail);
        const perLine = max(1, cast(int) floor((avail + panelGap) / (panelW + panelGap)));
        foreach (i; 0 .. 3)
        {
            const lineStart = i / perLine * perLine, inLine = min(perLine, 3 - lineStart);
            const lineW = inLine * panelW + (inLine - 1) * panelGap;
            const px0 = f.x + (f.width - lineW) / 2 + (i - lineStart) * (panelW + panelGap);
            const py0 = y + (i / perLine) * (20 + boxH + panelGap);
            panel(f, i, px0, py0, panelW);
        }
        const lines = (3 + perLine - 1) / perLine;
        const contentBottom = y + lines * (20 + boxH) + (lines - 1) * panelGap + 60 + scroll_;
        scroll.end(contentBottom - f.y, f.height);

        const meta = Style(Family.sans, 11);
        f.creditDrawn = true;
        kit.textRight(credit, meta, f.x + f.width - 16,
            kit.baselineIn(f.y + f.height - 12 - 11, 11, meta), fade(white, 0.28f));
        kit.text(format!"palette %s glyphs in %.1f ms · step %.0f µs · rows %.1f µs · %s glyphs drawn in %.0f µs"(
            palette_.length, paletteMillis_, simMicros_, rowMicros_, drawn_, drawMicros_), meta, f.x + 16,
            kit.baselineIn(f.y + f.height - 12 - 11, 11, meta), fade(white, 0.28f));
    }

    private static double ema(double avg, double v) => avg == 0 ? v : avg * 0.9 + v * 0.1;

    // `linear-gradient(180deg, #0a0a12, #06060a)` in bands.
    private static void background(ref Frame f)
    {
        enum bands = 48;
        foreach (b; 0 .. bands)
        {
            const t = (b + 0.5f) / bands;
            const top = f.y + f.height * b / bands, bottom = f.y + f.height * (b + 1) / bands;
            f.kit.fill(f.x, top, f.width, bottom - top, mix(rgb(0x0a0a12), rgb(0x06060a), t));
        }
    }

    private void panel(ref Frame f, int which, double x, double y, double w)
    {
        auto kit = f.kit;
        const label = Style(Family.sans, 10, 500, false, 1.5);
        // Letter-spacing trails the last letter too: centre the box CSS lays out.
        kit.textCentred(labels[which], label, x + w / 2 + 0.75, kit.baselineIn(y, 10, label), rgb(0xffffff, 0.3f));
        y += 20;

        // The art box: outer shadow, the 1 px ring, the translucent black fill.
        const page = mix(rgb(0x0a0a12), rgb(0x06060a), cast(float) gradientAt(y + boxH / 2 - f.y, f.height));
        const box = mix(page, rgb(0x000000), 0.4f);
        kit.shadow(x, y, w, boxH, 10, 20, 0, rgb(0x000000, 0.3f), 0, 4);
        kit.rounded(x, y, w, boxH, 10, mix(box, rgb(0xffffff), 0.05f));
        kit.rounded(x + 1, y + 1, w - 2, boxH - 2, 9, box);
        // One clip at a time: the box's, cut to the page's.
        const clipTop = max(y, f.y), clipBottom = min(y + boxH, f.y + f.height);
        kit.clip(x, clipTop, w, max(0.0, clipBottom - clipTop));
        const cx = x + artPadding, cy = y + artPadding, cw = w - artPadding * 2;
        final switch (which)
        {
        case 0:
            // `object-fit: contain` of the 220 × 224 canvas in the art area.
            const s = min(cw / canvasW, artH / cast(double) canvasH);
            kit.image(image_, cx + (cw - canvasW * s) / 2, cy + (artH - canvasH * s) / 2, canvasW * s,
                canvasH * s, canvasW, canvasH);
            break;
        case 1:
            drawProportional(f, cx, cy, cw);
            break;
        case 2:
            const st = monoStyle;
            const step = kit.step(kit.font(st).stack.primary, st.size);
            const ink = rgb(0x829bd2, 0.7f);
            const left = cx + max(0.0, (cw - monoWidth_) / 2);
            foreach (r; 0 .. rows)
                kit.canvas.flowTextAtBaselinePx(step, mono_[r][], px(left * kit.scale),
                    px(kit.baselineIn(cy + r * lineHeight, lineHeight, st) * kit.scale), ink, ClusterDirection.ltr);
            break;
        }
        kit.clip(f.x, f.y, f.width, f.height);
    }

    // Each row centred (or start-aligned when wider than the box), glyph by glyph.
    private void drawProportional(ref Frame f, double cx, double cy, double cw)
    {
        auto kit = f.kit;
        const t0 = MonoTime.currTime;
        int[6] steps;
        foreach (ubyte v; 0 .. 6)
            steps[v] = kit.step(kit.font(serif(v)).stack.primary, fontSize);
        vec4[11] gold;
        foreach (a; 1 .. 11)
            gold[a] = rgb(0xc4a35a, a / 10.0f);
        const rowStyle = Style(Family.serif, fontSize, 400);
        size_t n;
        foreach (r; 0 .. rows)
        {
            const left = cx + max(0.0, (cw - widths_[r]) / 2);
            const baseline = px(kit.baselineIn(cy + r * lineHeight, lineHeight, rowStyle) * kit.scale);
            foreach (g; glyphs_[r][0 .. counts_[r]])
                kit.canvas.flowTextAtBaselinePx(steps[g.variant], ascii[g.ch .. g.ch + 1],
                    px((left + g.x) * kit.scale), baseline, gold[g.alpha], ClusterDirection.ltr);
            n += counts_[r];
        }
        drawn_ = n;
        drawMicros_ = ema(drawMicros_, (MonoTime.currTime - t0).total!"nsecs" / 1000.0);
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in WheelEvent w) { scroll.wheel(w); },
            (in _) {},
        );
    }
}

/**
Where `offset` below the page's top falls in its `height`-tall gradient,
from 0 to 1: a panel wrapped below the fold takes the bottom colour, and a
page with no height (a window as short as the tab bar) the top one.
*/
double gradientAt(double offset, double height) @safe pure nothrow @nogc
    => height > 0 ? max(0.0, min(1.0, offset / height)) : 0;

@("ascii.gradientAt.clamped")
@safe pure nothrow @nogc unittest
{
    assert(gradientAt(150, 300) == 0.5);
    assert(gradientAt(900, 300) == 1, "a wrapped panel below the fold");
    assert(gradientAt(150, 0) == 0, "no page: no division by its height");
    assert(gradientAt(-20, 300) == 0);
}
