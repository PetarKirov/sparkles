/**
Rich Text (pretext `pages/demos/rich-note.ts`, `rich-note.model.ts`): one
note of mixed inline content laid out as a single paragraph: body text,
links, code spans, five tones of atomic chips, two custom emoji and an
image, with Chinese, Arabic and emoji in the copy.

The note is one `prepareInline` paragraph. Code spans carry their padding
as `extraWidth` (charged on every line they reach), chips are atomic with
theirs, and the emoji and the image are boxes measured by width alone. Lines
come from `walkLines`; each line's runs from `lineRuns`, in visual (bidi)
order, merged into one fragment per item so a pill or an underline spans
the item's whole part of the line. A line is 34 px, or as tall as its
tallest box, which hangs from the line's top (`rich-note.model.ts:229-255`).
*/
module pages.rich_note;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : sqrt;

import sparkles.input : Event, match, PointerAction, PointerEvent, WheelEvent;
import sparkles.shaders : v4, vec4;
import sparkles.text_layout;
import sparkles.ui.image : ImageHandle;

import kit;

/// Every line's height, and the most a box may raise it to is its own height.
enum double lineHeight = 34;
/// The note's side padding (narrow viewports: the smaller).
enum double notePadX = 20, narrowNotePadX = 14;
/// The body width's bounds and default, and the page margin it leaves.
enum double bodyMinWidth = 260, bodyDefaultWidth = 516, bodyMaxWidth = 760, pageMargin = 28;
/// A code span's and a chip's side padding.
enum float codePadX = 7, chipPadX = 11;
/// A custom emoji paints this square, centred in a box this wide and a line tall.
enum double emojiSize = 24, emojiBoxWidth = 28;

/// What an item of the note is.
enum Kind : ubyte { body, link, code, chip, emoji, image }

/// A chip's colours.
enum Tone : ubyte { none, mention, status, priority, time, count }

/// One item of the note, as the model keeps it (`rich-note.model.ts:146-177`).
struct Spec
{
    Kind kind;
    /// The text; an emoji's name.
    string text;
    Tone tone;
    /// A link's target.
    string href;
    /// A box's size.
    double width = 0, height = 0;
}

private Spec body(string t) => Spec(Kind.body, t);
private Spec code(string t) => Spec(Kind.code, t);
private Spec link(string t) => Spec(Kind.link, t, Tone.none, "https://x.com/_chenglou");
private Spec chip(string t, Tone tone) => Spec(Kind.chip, t, tone);
private Spec emoji(string name) => Spec(Kind.emoji, name, Tone.none, null, emojiBoxWidth, lineHeight);

/// The note pretext's demo shows (MIT, pretext).
immutable Spec[] noteSpecs = [
    body("Ship "), chip("@maya", Tone.mention), body("'s "), code("rich-note"), body(" card once "),
    code("pre-wrap"), body(" lands "), emoji("party"), body(". Status "), chip("blocked", Tone.status),
    body(" by "), link("vertical text"),
    body(" research, but 北京 copy and Arabic QA are both green ✅. Keep "), chip("جاهز", Tone.status),
    body(" for "), code("Cmd+K"),
    body(" docs; the review bundle now includes 中文 labels, عربي fallback, the new empty state "),
    Spec(Kind.image, "Empty state mock", Tone.none, null, 88, 56),
    body(" and one more launch pass 🚀 for "), chip("Fri 2:30 PM", Tone.time), body(". Keep "),
    code("layoutNextLine()"), body(" public, tag this "), chip("P1", Tone.priority), body(", keep "),
    chip("3 reviewers", Tone.count), body(", and route feedback to "), link("design sync"), emoji("sparkles"),
    body("."),
];

/// The note's specs as inline items in the three fonts.
InlineItem[] noteItems(const(Spec)[] specs, Font bodyFont, Font codeFont, Font chipFont) @safe pure nothrow
{
    InlineItem[] items;
    foreach (ref s; specs)
        final switch (s.kind)
        {
        case Kind.body:
        case Kind.link:
            items ~= InlineItem.of(s.text, bodyFont);
            break;
        case Kind.code:
            items ~= InlineItem.of(s.text, codeFont, false, codePadX * 2);
            break;
        case Kind.chip:
            items ~= InlineItem.of(s.text, chipFont, true, chipPadX * 2);
            break;
        case Kind.emoji:
        case Kind.image:
            items ~= InlineItem.object(cast(float) s.width, bodyFont);
            break;
        }
    return items;
}

/// An item's part of a line: from its left padding edge to its right one, from the line's left.
struct Fragment
{
    size_t item;
    float left = 0, right = 0;
}

/// A laid-out line: its range, its top and height, its fragments in visual order.
struct RichLine
{
    LineRange range;
    double top = 0, height = 0;
    Fragment[] fragments;
}

/**
The note's lines at `width`: each `lineHeight` tall, or as tall as its
tallest box (`rich-note.model.ts:229-255`), with one fragment per item run
of consecutive visual runs.
*/
RichLine[] layoutNote(ref const Prepared p, const(Spec)[] specs, float width) @safe
{
    RichLine[] lines;
    double top = 0;
    walkLines!((in LineRange range) {
        RichLine line = { range: range, top: top, height: lineHeight };
        lineRuns!((LineRun r) {
            // A hyphen sits in the padding, and the decoration, of the text it follows.
            const half = p.itemInfo[r.paddedItem].extraWidth / 2;
            const right = r.x + r.width + (r.itemEnd ? half : 0);
            if (line.fragments.length && line.fragments[$ - 1].item == r.paddedItem)
                line.fragments[$ - 1].right = right;
            else
                line.fragments ~= Fragment(r.paddedItem, r.x - (r.itemStart ? half : 0), right);
            if (r.box && specs[r.item].height > line.height)
                line.height = specs[r.item].height;
        })(p, range);
        lines ~= line;
        top += line.height;
    })(p, width);
    return lines;
}

/// The body width for a viewport and a request, its maximum, and the note's padding.
double[3] resolveBodyWidth(double viewport, bool narrow, double requested) @safe pure nothrow @nogc
{
    const pad = narrow ? narrowNotePadX : notePadX;
    const maxBody = max(bodyMinWidth, min(bodyMaxWidth, viewport - pageMargin * 2 - pad * 2));
    return [max(bodyMinWidth, min(maxBody, requested)), maxBody, pad];
}

// --- Pixels: the emoji and the image, rasterized once per device scale ------------------------

// Straight RGBA, painted shape by shape with 4×4 supersampling, in CSS px scaled by `s`.
private struct Raster
{
    int w, h;
    double s;
    ubyte[] px;

    this(double cssW, double cssH, double scale)
    {
        s = scale;
        w = cast(int) (cssW * scale + 0.5);
        h = cast(int) (cssH * scale + 0.5);
        px = new ubyte[w * h * 4];
    }

    // Paints `c` where `inside(x, y)` (CSS px) holds.
    void shape(scope bool delegate(double x, double y) inside, vec4 c)
    {
        foreach (y; 0 .. h)
            foreach (x; 0 .. w)
            {
                int hits;
                foreach (sy; 0 .. 4)
                    foreach (sx; 0 .. 4)
                        hits += inside((x + (sx + 0.5) / 4) / s, (y + (sy + 0.5) / 4) / s);
                if (hits)
                    over(x, y, c, hits / 16.0f);
            }
    }

    // Paints the colour `colourAt(x, y)` everywhere.
    void field(scope vec4 delegate(double x, double y) colourAt)
    {
        foreach (y; 0 .. h)
            foreach (x; 0 .. w)
                over(x, y, colourAt((x + 0.5) / s, (y + 0.5) / s), 1);
    }

    void over(int x, int y, vec4 c, float coverage)
    {
        auto d = px[(y * w + x) * 4 .. (y * w + x) * 4 + 4];
        const a = c.array[3] * coverage, da = d[3] / 255.0f;
        const oa = a + da * (1 - a);
        if (oa <= 0)
            return;
        foreach (k; 0 .. 3)
            d[k] = cast(ubyte) ((c.array[k] * a + d[k] / 255.0f * da * (1 - a)) / oa * 255 + 0.5f);
        d[3] = cast(ubyte) (oa * 255 + 0.5f);
    }

    // Keeps only what is inside a rounded rectangle of the whole raster.
    void roundCorners(double r)
    {
        const cw = w / s, ch = h / s;
        foreach (y; 0 .. h)
            foreach (x; 0 .. w)
            {
                int hits;
                foreach (sy; 0 .. 4)
                    foreach (sx; 0 .. 4)
                        hits += inRounded((x + (sx + 0.5) / 4) / s, (y + (sy + 0.5) / 4) / s, 0, 0, cw, ch, r);
                px[(y * w + x) * 4 + 3] = cast(ubyte) (px[(y * w + x) * 4 + 3] * hits / 16);
            }
    }
}

private bool inRounded(double x, double y, double x0, double y0, double w, double h, double r) @safe pure nothrow @nogc
{
    if (x < x0 || y < y0 || x >= x0 + w || y >= y0 + h)
        return false;
    const cx = x < x0 + r ? x0 + r : x > x0 + w - r ? x0 + w - r : x;
    const cy = y < y0 + r ? y0 + r : y > y0 + h - r ? y0 + h - r : y;
    return (x - cx) * (x - cx) + (y - cy) * (y - cy) <= r * r;
}

// Even-odd point in polygon.
private bool inPolygon(scope const(double[2])[] pts, double x, double y) @safe pure nothrow @nogc
{
    bool inside;
    foreach (i; 0 .. pts.length)
    {
        const a = pts[i], b = pts[(i + 1) % pts.length];
        if ((a[1] > y) != (b[1] > y) && x < a[0] + (y - a[1]) / (b[1] - a[1]) * (b[0] - a[0]))
            inside = !inside;
    }
    return inside;
}

// Within `w / 2` of the polyline `pts`.
private bool nearPolyline(scope const(double[2])[] pts, double w, double x, double y) @safe pure nothrow @nogc
{
    foreach (i; 0 .. pts.length - 1)
    {
        const a = pts[i], b = pts[i + 1];
        const dx = b[0] - a[0], dy = b[1] - a[1];
        double t = ((x - a[0]) * dx + (y - a[1]) * dy) / (dx * dx + dy * dy);
        t = t < 0 ? 0 : t > 1 ? 1 : t;
        const ex = a[0] + t * dx - x, ey = a[1] + t * dy - y;
        if (ex * ex + ey * ey <= w * w / 4)
            return true;
    }
    return false;
}

// A four-pointed star: points alternating `outer` and `inner` from the centre.
private double[2][8] star(double cx, double cy, double outer, double inner) @safe pure nothrow @nogc
{
    const d = inner * 0.7071;
    return [[cx, cy - outer], [cx + d, cy - d], [cx + outer, cy], [cx + d, cy + d], [cx, cy + outer],
        [cx - d, cy + d], [cx - outer, cy], [cx - d, cy - d]];
}

// A party popper on a 24 px square: a cone with dots, confetti and streamers.
private Raster partyPopper(double scale)
{
    auto r = Raster(emojiSize, emojiSize, scale);
    static immutable double[2][3] cone = [[2, 22], [7.5, 8.5], [15.5, 16.5]];
    r.shape((x, y) => inPolygon(cone[], x, y), rgb(0xf0a830));
    static immutable double[2][3] shade = [[2, 22], [7.5, 8.5], [8.6, 9.6]];
    r.shape((x, y) => inPolygon(shade[], x, y), rgb(0xd88a1c));
    foreach (d; [[5.4, 18.3, 1.2], [8.6, 15.2, 1.1], [10.8, 17.8, 1.0], [7.2, 12.4, 0.8]])
        r.shape((x, y) => (x - d[0]) * (x - d[0]) + (y - d[1]) * (y - d[1]) <= d[2] * d[2], rgb(0xc8432f));
    static immutable double[2][4] streamer = [[11, 8.5], [12.6, 6], [11.6, 3.6], [13, 1.6]];
    r.shape((x, y) => nearPolyline(streamer[], 1.4, x, y), rgb(0x3f8a55));
    static immutable double[2][4] ribbon = [[15.5, 13.2], [18, 11.6], [20.4, 12.6], [22.4, 11]];
    r.shape((x, y) => nearPolyline(ribbon[], 1.4, x, y), rgb(0x7a4fb0));
    foreach (d; [[15.6, 5.4, 1.5, 0x2f6fb0], [20.6, 8, 1.3, 0xc8432f], [18.4, 3, 0.9, 0xe0b030],
            [21.6, 16.4, 1.0, 0x2f6fb0]])
        r.shape((x, y) => (x - d[0]) * (x - d[0]) + (y - d[1]) * (y - d[1]) <= d[2] * d[2], rgb(cast(uint) d[3]));
    static immutable double[2][4] flake = [[16.4, 8.6], [18, 8], [18.5, 9.4], [16.9, 10]];
    r.shape((x, y) => inPolygon(flake[], x, y), rgb(0xe0b030));
    return r;
}

// Sparkles on a 24 px square: three four-pointed stars.
private Raster sparkleStars(double scale)
{
    auto r = Raster(emojiSize, emojiSize, scale);
    const big = star(9.5, 11, 7.8, 2.2), small = star(18.6, 16.8, 4.2, 1.2), tiny = star(18.2, 5, 2.8, 0.8);
    r.shape((x, y) => inPolygon(big[], x, y), rgb(0xf2b632));
    r.shape((x, y) => inPolygon(small[], x, y), rgb(0xf2b632));
    r.shape((x, y) => inPolygon(tiny[], x, y), rgb(0xf6cc62));
    const glint = star(9.5, 11, 2.6, 0.9);
    r.shape((x, y) => inPolygon(glint[], x, y), rgb(0xfff1c4));
    return r;
}

// An "empty state" picture: a sky, two hills and a sun, its corners rounded and ringed.
private Raster landscape(double w, double h, double scale)
{
    auto r = Raster(w, h, scale);
    const sky0 = rgb(0xcfe0ea), sky1 = rgb(0xf1e6d8);
    r.field((x, y) => mix(sky0, sky1, cast(float) (y / h)));
    // CSS linear gradients at 200° and 160°: hard stops at 51% and 59% along each ray.
    double along(double x, double y, double deg)
    {
        import std.math : cos, sin, PI, abs;
        const a = deg * PI / 180, dx = sin(a), dy = -cos(a);
        const len = abs(w * dx) + abs(h * dy);
        return ((x - w / 2) * dx + (y - h / 2) * dy) / len + 0.5;
    }
    r.shape((x, y) => along(x, y, 200) >= 0.505, rgb(0x5f7d5a));
    r.shape((x, y) => along(x, y, 160) >= 0.585, rgb(0x7f9a73));
    // The sun: a circle at 70% 32%, 9% of the ray to the farthest corner.
    const sx = w * 0.7, sy = h * 0.32;
    const sr = 0.095 * sqrt(sx * sx + (h - sy) * (h - sy));
    r.shape((x, y) => (x - sx) * (x - sx) + (y - sy) * (y - sy) <= sr * sr, rgb(0xf3c567));
    r.shape((x, y) => !inRounded(x, y, 1, 1, w - 2, h - 2, 5), rgb(0x201b18, 0.12));
    r.roundCorners(6);
    return r;
}

// --- The page --------------------------------------------------------------------------------

private immutable string ledeText = "Rich text rendered as text runs, links, code spans, atomic chips, and boxes "
    ~ "for a custom emoji or an image. Adjust the text width to watch the chips stay whole while the surrounding "
    ~ "text and code keep wrapping naturally when space gets tight.";

/// A chip tone's fill, ring and ink (`rich-note.html:148-152`).
private struct ToneColours
{
    vec4 bg, ring, ink;
}

private ToneColours toneColours(Tone t) @safe pure nothrow @nogc
{
    final switch (t)
    {
    case Tone.none:
    case Tone.mention:
        return ToneColours(v4(21 / 255.0f, 90 / 255.0f, 136 / 255.0f, 0.12f),
            v4(21 / 255.0f, 90 / 255.0f, 136 / 255.0f, 0.12f), rgb(0x155a88));
    case Tone.status:
        return ToneColours(v4(196 / 255.0f, 129 / 255.0f, 20 / 255.0f, 0.12f),
            v4(196 / 255.0f, 129 / 255.0f, 20 / 255.0f, 0.14f), rgb(0x916207));
    case Tone.priority:
        return ToneColours(v4(176 / 255.0f, 44 / 255.0f, 44 / 255.0f, 0.10f),
            v4(176 / 255.0f, 44 / 255.0f, 44 / 255.0f, 0.14f), rgb(0x8e2323));
    case Tone.time:
        return ToneColours(v4(70 / 255.0f, 118 / 255.0f, 77 / 255.0f, 0.11f),
            v4(70 / 255.0f, 118 / 255.0f, 77 / 255.0f, 0.14f), rgb(0x355f38));
    case Tone.count:
        return ToneColours(v4(67 / 255.0f, 57 / 255.0f, 122 / 255.0f, 0.10f),
            v4(67 / 255.0f, 57 / 255.0f, 122 / 255.0f, 0.13f), rgb(0x483e83));
    }
}

// `c` composited over the opaque `under`.
private vec4 over(vec4 under, vec4 c) @safe pure nothrow @nogc => mix(under, v4(c.array[0], c.array[1], c.array[2], 1),
    c.array[3]);

/// The Rich Text page.
final class RichNote : Page
{
    private Paragraph note_, lede_;
    private bool ready_;
    private Slider width_ = Slider("", bodyDefaultWidth, bodyMinWidth, bodyMaxWidth);
    private double requested_ = bodyDefaultWidth;
    private double scale_ = 0;
    private Raster[3] rasters_;
    private ImageHandle[3] images_;
    private bool registered_;
    private HitBox[] linkBoxes_;
    private size_t[] linkItems_;
    private double scroll_ = 0;

    string name() => "Rich Text";
    string blurb() => "Text, links, code spans, atomic chips, custom emoji and an image in one paragraph.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style bodyStyle() => Style(Family.sans, 17, 500);
    private static Style codeStyle() => Style(Family.mono, 14, 600);
    private static Style chipStyle() => Style(Family.sans, 12, 700);
    private static Style ledeStyle() => Style(Family.sans, 15);

    private void rasterize(Kit kit)
    {
        rasters_ = [partyPopper(kit.scale), sparkleStars(kit.scale), landscape(88, 56, kit.scale)];
        foreach (i, ref r; rasters_)
            if (registered_)
                kit.replaceImage(images_[i], r.px, r.w, r.h);
            else
                images_[i] = kit.addImage(r.px, r.w, r.h);
        registered_ = true;
        scale_ = kit.scale;
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
        {
            const items = noteItems(noteSpecs, kit.font(bodyStyle), kit.font(codeStyle), kit.font(chipStyle));
            kit.prepareInline(note_, items);
            kit.prepare(lede_, ledeText, ledeStyle);
            ready_ = true;
        }
        if (scale_ != kit.scale)
            rasterize(kit);
        const ink = rgb(0x201b18), muted = rgb(0x6d645d), accent = rgb(0x955f3b), rule = rgb(0xd8cec3);
        const panel = mix(rgb(0xfffdf8), rgb(0xffffff), 0.06f);
        const narrow = f.width <= 640;

        // Layout (`rich-note.model.ts:258-306`).
        const resolved = resolveBodyWidth(f.width, narrow, requested_);
        const bodyWidth = resolved[0], pad = resolved[2];
        width_.min = bodyMinWidth;
        width_.max = resolved[1];
        width_.value = bodyWidth;
        const t0 = MonoTime.currTime;
        auto lines = layoutNote(note_, noteSpecs, cast(float) bodyWidth);
        f.layoutMicros += (MonoTime.currTime - t0).total!"nsecs" / 1000.0;
        const bodyHeight = lines.length ? lines[$ - 1].top + lines[$ - 1].height : lineHeight;

        // The page's vertical gradient.
        enum bands = 48;
        foreach (i; 0 .. bands)
            kit.fill(f.x, f.y + f.height * i / bands, f.width, f.height / bands + 1,
                mix(rgb(0xfbf7f0), rgb(0xf5f1ea), cast(float) i / (bands - 1)));

        const pageWidth = min(940.0, f.width - (narrow ? 20 : 32));
        const pageX = f.x + (f.width - pageWidth) / 2;
        const introW = min(720.0, pageWidth);
        const introX = pageX + (pageWidth - introW) / 2;
        double y = f.y + (narrow ? 22 : 32) - scroll_;
        kit.text("DEMO", Style(Family.mono, 12, 400, false, 12 * 0.08), introX, y + 12, accent);
        y += 14.4 + 8;
        const h1 = narrow ? 30.0 : 34.0;
        kit.text("Rich Text", Style(Family.serif, h1, 700), introX, y + h1 * 0.87, ink);
        y += h1 * 1.08 + 10;
        const ledeW = min(introW, 63 * kit.width("0", ledeStyle));
        y += kit.paragraph(lede_, introX, y, ledeW, 15 * 1.52, ledeStyle, muted) + 20;

        // The toolbar: label, slider, value.
        {
            const tw = introW, th = 16 * 2 + 20.0;
            kit.shadow(introX, y, tw, th, 18, 40, 0, rgb(0x362817, 0.08), 0, 18);
            kit.rounded(introX, y, tw, th, 18, rule);
            kit.rounded(introX + 1, y + 1, tw - 2, th - 2, 17, mix(rgb(0xfffdf8), rgb(0xffffff), 0.08f));
            const labelStyle = Style(Family.mono, 11, 600, false, 11 * 0.08);
            const valueStyle = Style(Family.sans, 13, 600);
            const cy = y + th / 2;
            const lw = kit.text("TEXT WIDTH", labelStyle, introX + 18, cy + 4, muted);
            const value = format!"%.0fpx"(bodyWidth);
            const vw = kit.width("760px", valueStyle);
            kit.textRight(value, valueStyle, introX + tw - 18, cy + 4.5, muted);
            const sx = introX + 18 + lw + 14, sw = tw - 36 - lw - vw - 28;
            width_.draw(kit, cast(int) sx, cast(int) (cy - 24), cast(int) sw, ink, accent, "");
            y += th + 24;
        }

        // The note.
        const noteW = bodyWidth + pad * 2, noteH = bodyHeight + 28;
        const noteX = pageX + (pageWidth - noteW) / 2;
        const radius = narrow ? 24.0 : 20.0;
        kit.shadow(noteX, y, noteW, noteH, radius, 40, 0, rgb(0x362817, 0.08), 0, 18);
        kit.rounded(noteX, y, noteW, noteH, radius, rule);
        kit.rounded(noteX + 1, y + 1, noteW - 2, noteH - 2, radius - 1, panel);
        const left = noteX + pad, bodyTop = y + 14;

        const bodyA = kit.ascent(bodyStyle);
        const codeA = kit.ascent(codeStyle), codeD = kit.descent(codeStyle);
        const chipA = kit.ascent(chipStyle), chipD = kit.descent(chipStyle);

        // Which link the pointer is over.
        size_t hovered = size_t.max;
        linkBoxes_.length = 0;
        linkItems_.length = 0;
        foreach (ref line; lines)
            foreach (fr; line.fragments)
                if (noteSpecs[fr.item].kind == Kind.link)
                {
                    const box = HitBox(left + fr.left, bodyTop + line.top, fr.right - fr.left, lineHeight);
                    linkBoxes_ ~= box;
                    linkItems_ ~= fr.item;
                    if (box.contains(f.pointerX, f.pointerY))
                        hovered = fr.item;
                }
        if (hovered != size_t.max)
            f.cursor = Affordance.activate;
        vec4 linkInk(size_t item) => item == hovered ? rgb(0x6b3f21) : accent;

        foreach (ref line; lines)
        {
            const top = bodyTop + line.top;
            const baseline = kit.baselineIn(top, lineHeight, bodyStyle);
            // Backgrounds and boxes, under the glyphs.
            foreach (fr; line.fragments)
            {
                const spec = noteSpecs[fr.item];
                const l = left + fr.left, w = fr.right - fr.left;
                final switch (spec.kind)
                {
                case Kind.body:
                case Kind.link:
                    break;
                case Kind.code: // padding 2px 7px 3px around the content area, radius 3
                    kit.rounded(l, baseline - codeA - 2, w, codeA + codeD + 5, 3, v4(17 / 255.0f, 31 / 255.0f,
                        43 / 255.0f, 0.08f));
                    break;
                case Kind.chip:
                    // 24 px tall, its 12 px text box centred, on the body's baseline, then 1 px up.
                    const chipTop = baseline - 1 - 6 - ((12 - (chipA + chipD)) / 2 + chipA);
                    const tone = toneColours(spec.tone);
                    const fill = over(panel, tone.bg);
                    kit.rounded(l, chipTop, w, 24, 12, over(fill, tone.ring));
                    kit.rounded(l + 1, chipTop + 1, w - 2, 22, 11, fill);
                    kit.text(spec.text, chipStyle, l + chipPadX, baseline - 1, tone.ink);
                    break;
                case Kind.emoji:
                    const which = spec.text == "party" ? 0 : 1;
                    kit.image(images_[which], l + (w - emojiSize) / 2, top + (lineHeight - emojiSize) / 2, emojiSize,
                        emojiSize, rasters_[which].w, rasters_[which].h);
                    break;
                case Kind.image:
                    kit.image(images_[2], l, top, spec.width, spec.height, rasters_[2].w, rasters_[2].h);
                    break;
                }
            }
            kit.drawLine(note_, line.range, cast(float) left, baseline, ink, PaintOptions.init, delegate vec4(size_t item) {
                const k = noteSpecs[item].kind;
                return k == Kind.chip ? v4(0, 0, 0, 0) : k == Kind.link ? linkInk(item) : ink;
            });
            // Links: underlined 0.14em below the baseline, 1 px thick.
            foreach (fr; line.fragments)
                if (noteSpecs[fr.item].kind == Kind.link)
                    kit.fill(left + fr.left, baseline + 17 * 0.14, fr.right - fr.left, 1, linkInk(fr.item));
        }
        cast(void) bodyA;
        const contentBottom = y + noteH + 48 + scroll_;
        scroll_ = max(0.0, min(scroll_, contentBottom - (f.y + f.height)));
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in PointerEvent p) {
                if (width_.event(p))
                    requested_ = width_.value;
                if (p.action == PointerAction.press)
                    foreach (i, box; linkBoxes_)
                        if (box.contains(p.pos.x, p.pos.y))
                        {
                            import std.process : browse;
                            browse(noteSpecs[linkItems_[i]].href);
                            break;
                        }
            },
            (in WheelEvent w) { scroll_ += w.exactY * 40; },
            (in _) {},
        );
    }
}

@("rich_note.layoutNote.fragmentsAndHeights")
@safe unittest
{
    TextEngine e;
    const font = Font(FontStack(e.fixedFace(500).value), 10); // 5 px per scalar
    static immutable Spec[4] specs = [
        Spec(Kind.body, "ab "), Spec(Kind.chip, "cd", Tone.mention), Spec(Kind.link, " ef gh"),
        Spec(Kind.image, "pic", Tone.none, null, 20, 50),
    ];
    const items = noteItems(specs[], font, font, font);
    assert(items[1].atomic && items[1].extraWidth == 22 && items[3].box && items[3].boxWidth == 20);
    Prepared p;
    assert(prepareInline(e, p, items).hasValue);
    // One line: "ab " 15, chip 10 + 22, " ef gh" 30, box 20.
    auto lines = layoutNote(p, specs[], 1000);
    assert(lines.length == 1 && lines[0].height == 50);
    with (lines[0])
    {
        assert(fragments.length == 4);
        assert(fragments[1] == Fragment(1, 15, 47)); // padding included
        assert(fragments[2].item == 2 && fragments[2].left == 52 && fragments[2].right == 77); // one span over its space
        assert(fragments[3] == Fragment(3, 77, 97)); // no space before the box
    }
    // Narrow: the box takes its own line, which grows to it; the others stay 34.
    auto narrow = layoutNote(p, specs[], 80);
    assert(narrow.length == 2 && narrow[0].height == 34 && narrow[1].height == 50 && narrow[1].top == 34);
}

@("rich_note.resolveBodyWidth.bounds")
@safe pure nothrow @nogc unittest
{
    assert(resolveBodyWidth(1400, false, 516) == [516.0, 760, 20]);
    assert(resolveBodyWidth(500, true, 516) == [416.0, 416, 14]);
    assert(resolveBodyWidth(300, true, 516) == [260.0, 260, 14]);
}
