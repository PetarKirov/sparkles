/**
Ellipsis (pretext `pages/demos/ellipsis.ts`, `ellipsis.model.ts`): text cut
to fit, with the cut worked out before anything is painted.

Four cards at one width and line limit: an English paragraph clamped with
"…" at its end, the same for an Arabic paragraph (right to left), a path
cut in the middle so its file name survives, and a paragraph whose "… more"
link opens it, cross-fading into the open state with "less" after it.

The copy is 16 px sans on a 24 px line. Every cut is cursor arithmetic over
one prepared paragraph: lines come from `nextLine`, and a line is cut at a
grapheme cluster boundary (`fillLine`). A cut can fall inside what shaping
joins (a kerned "AV", an "ffi" ligature), so a cut fragment is measured as
it is drawn, its bytes shaped on their own from the cut (`widthOf`, the
page's `Kit.drawnWidth`), and the page draws that same fragment. Pretext
leaves the right-to-left card to the browser; here `lineRuns` orders it
(UAX #9), so the same code draws both directions.
*/
module pages.ellipsis;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : abs, exp;

import sparkles.input : Event, match, PointerAction, PointerEvent, WheelEvent;
import sparkles.shaders : vec4;
import sparkles.text_layout;

import kit;

/// The line height every card uses, in pixels.
enum double lineHeight = 24;
/// The most lines the slider allows, and the default.
enum maxLinesLimit = 5, defaultLines = 3;
/// The text width's default and bounds.
enum double defaultTextWidth = 300, minTextWidth = 120, maxTextWidthLimit = 440;
private enum double pageMaxWidth = 480, pageMarginX = 16, narrowPageMarginX = 10, narrowViewport = 640;
private enum double cardPadX = 16, cardPadY = 12;
/// How far a piece may run past its room and still fit: a rounding step (`ellipsis.model.ts:84`).
enum float fitTolerance = 1.0f / 64;
// The fade covers 63% of what is left of it every 60 ms, and rests within 0.05 px (`ellipsis.ts:89-91`).
private enum double fadeTimeConstant = 0.060, fadeRest = 0.05;

/// The widths of what follows a cut, in the paragraph's font.
struct TailWidths
{
    /// "…"
    float ellipsis = 0;
    /// A no-break space: the space a piece ends at, which its width leaves out.
    float space = 0;
    /// "… more", and a space then "less".
    float more = 0, less = 0;
}

/// A cut line: its range, and its advance with a kept trailing space counted.
struct Cut
{
    LineRange line;
    float advance = 0;
}

// Whether `piece` ends at a collapsible space (which hangs, and its width leaves out).
private bool endsAtSpace(ref const Prepared p, in LineRange piece) @safe pure nothrow @nogc
    => piece.end.cluster == 0 && piece.end.segment > piece.start.segment
        && p.kinds[piece.end.segment - 1] == SegmentKind.space;

/**
The start of the line at `start` that fits in `room`, cut between any two
grapheme clusters (`ellipsis.model.ts:137-153`): every cluster boundary from
`start` on is a candidate, the fragment up to it measured by `widthOf` as it
is drawn (shaped on its own from the cut, so a cut inside a kerned pair or a
ligature fits by the glyphs it will show), until one no longer fits. The
fragment's width leaves out the space it ends at, so that space is counted
here. Never past a hard break. `cut.line.width` is the fragment's drawn width.
*/
Cut fillLine(alias widthOf)(ref const Prepared p, Cursor start, float room, float spaceWidth)
{
    Cut cut;
    cut.line.start = cut.line.end = start;
    for (size_t s = start.segment; s < p.length; ++s)
    {
        if (p.kinds[s] == SegmentKind.hardBreak)
            break;
        const count = p.clusterCount(s);
        foreach (uint k; (s == start.segment ? start.cluster : 0) + 1 .. count + 1)
        {
            const end = k < count ? Cursor(cast(uint) s, k) : Cursor(cast(uint) s + 1, 0);
            const fragment = LineRange(start, end);
            const w = widthOf(p, fragment);
            if (w > room + fitTolerance)
                return cut;
            cut.line.end = end;
            cut.line.width = w;
            cut.advance = w;
            if (endsAtSpace(p, fragment) && w + spaceWidth <= room)
                cut.advance = w + spaceWidth;
        }
    }
    return cut;
}

/// A clamped paragraph: the lines shown, the last one's advance, and whether text was cut.
struct Clamp
{
    LineRange[] lines;
    /// The advance of the last line, where its tail goes.
    float lastAdvance = 0;
    bool truncated;
    /// The last line is a fragment `fillLine` cut: drawn on its own, as measured.
    bool lastCut;
    double height = 0;
}

/**
The first `maxLines` lines at `width`. When text is left over, the last line
leaves `tailWidth` free, as `-webkit-line-clamp` does: it breaks where it
would without the clamp if the tail still fits after it, and otherwise is
cut after the last cluster that leaves the tail room
(`ellipsis.model.ts:160-178`).
*/
Clamp clampLines(alias widthOf)(ref const Prepared p, float width, size_t maxLines, float tailWidth,
    float spaceWidth)
{
    Clamp r;
    Cursor cursor, lastStart;
    foreach (_; 0 .. maxLines)
    {
        LineRange line;
        if (!nextLine(p, width, cursor, line))
            return r;
        r.lines ~= line;
        r.lastAdvance = line.width;
        lastStart = cursor;
        cursor = line.end;
    }
    LineRange rest;
    if (!nextLine(p, width, cursor, rest))
        return r;
    if (r.lastAdvance + tailWidth > width)
    {
        const cut = fillLine!widthOf(p, lastStart, width - tailWidth, spaceWidth);
        r.lines[$ - 1] = cut.line;
        r.lastAdvance = cut.advance;
        r.lastCut = true;
    }
    return r;
}

/// A paragraph clamped to `maxLines` with an ellipsis (`ellipsis.model.ts:181-188`).
Clamp layoutClamp(alias widthOf)(ref const Prepared p, float width, size_t maxLines, in TailWidths tails)
{
    const count = countLines(p, width);
    auto r = clampLines!widthOf(p, width, maxLines, tails.ellipsis, tails.space);
    r.truncated = count > maxLines;
    r.height = min(count, maxLines) * lineHeight;
    return r;
}

/// A one-line label's cut points: each grapheme's start, and where its file name starts.
struct Label
{
    Cursor[] starts;
    /// The index in `starts` of the last "/", 0 without one.
    size_t nameStart;
}

/**
Every place `p` can be cut: the start of each grapheme cluster
(`ellipsis.model.ts:98-112`). Enumerated from the prepared clusters rather
than as the lines at width 0, which keep together what shaping joins (a
kerned "AV") and so would miss a cut inside it.
*/
Label makeLabel(ref const Prepared p) @safe pure nothrow
{
    Label l;
    foreach (s; 0 .. p.length)
        foreach (uint c; 0 .. p.clusterCount(s))
        {
            if (p.text[p.clusterStart(s, c) .. p.clusterStart(s, c + 1)] == "/")
                l.nameStart = l.starts.length;
            l.starts ~= Cursor(cast(uint) s, c);
        }
    return l;
}

/// A label cut in the middle: the head, an ellipsis, the tail.
struct Middle
{
    /// The label fits whole: `head` is all of it, drawn as the paragraph's line.
    bool whole;
    /// Cut fragments, each drawn on its own, as measured.
    LineRange head, tail;
    /// The head's and the tail's advances as they are drawn, shaped from their cuts.
    float headAdvance = 0, tailAdvance = 0;
}

/**
One line keeping a label's start and end around an ellipsis
(`ellipsis.model.ts:195-216`): the end is the file name with its slash where
the room holds it, otherwise the longest run of clusters that fits half the
room; the start fills what is left. Either may be cut inside what shaping
joins, so `widthOf` gives each fragment's advance as it is drawn, shaped
from its cut.
*/
Middle layoutMiddle(alias widthOf)(ref const Prepared p, in Label label, float width, in TailWidths tails)
{
    Middle m;
    if (!nextLine(p, float.infinity, Cursor.init, m.head) || m.head.width <= width)
    {
        m.whole = true;
        m.headAdvance = m.head.width;
        return m;
    }
    const room = width - tails.ellipsis;
    LineRange name;
    bool found;
    if (label.nameStart > 0 && nextLine(p, float.infinity, label.starts[label.nameStart], name))
    {
        const w = widthOf(p, name);
        if (w <= room)
        {
            m.tail = name;
            m.tailAdvance = w;
            found = true;
        }
    }
    if (!found)
        for (size_t i = label.starts.length - 1; i > 0; --i)
        {
            LineRange rest;
            if (!nextLine(p, float.infinity, label.starts[i], rest))
                break;
            const w = widthOf(p, rest);
            if (w > room / 2)
                break;
            m.tail = rest;
            m.tailAdvance = w;
            found = true;
        }
    const tailWidth = m.tailAdvance;
    const head = fillLine!widthOf(p, Cursor.init, room - tailWidth, tails.space);
    m.head = head.line;
    m.headAdvance = head.advance;
    return m;
}

/// A paragraph that ends with a link: its lines, the line the link follows (-1: none), its height.
struct More
{
    LineRange[] lines;
    ptrdiff_t linkLine = -1;
    double height = 0;
    /// The advance of the link's line, where the link's prefix goes.
    float linkAdvance = 0;
    /// The link's line is a fragment `fillLine` cut: drawn on its own, as measured.
    bool linkCut;
}

/**
Closed, a paragraph of more than `maxLines` lines is clamped to them with
"… more" room; open, it shows every line, and "less" follows the last one
where it fits, or takes a line of its own (`ellipsis.model.ts:220-230`).
*/
More layoutMore(alias widthOf)(ref const Prepared p, float width, size_t maxLines, bool open,
    in TailWidths tails)
{
    const count = countLines(p, width);
    if (count > maxLines && !open)
    {
        auto c = clampLines!widthOf(p, width, maxLines, tails.more, tails.space);
        return More(c.lines, cast(ptrdiff_t) maxLines - 1, maxLines * lineHeight, c.lastAdvance, c.lastCut);
    }
    More m;
    LineRange line;
    for (Cursor at; nextLine(p, width, at, line); at = line.end)
        m.lines ~= line;
    m.height = m.lines.length * lineHeight;
    if (count <= maxLines)
        return m;
    if (m.lines[$ - 1].width + tails.less > width)
    {
        const end = m.lines[$ - 1].end;
        m.lines ~= LineRange(end, end);
    }
    m.linkLine = cast(ptrdiff_t) m.lines.length - 1;
    m.linkAdvance = m.lines[$ - 1].width;
    m.height = m.lines.length * lineHeight;
    return m;
}

/**
One frame of the link row's fade toward `dest` (`ellipsis.ts:274-280`):
exponential decay, closed-form, so a frame of any length lands on the same
curve. `fadedAt` is the time of the frame that last moved it, NaN at rest;
`span` is the height the fade moves the box through.
*/
void stepFade(ref double fade, ref double fadedAt, double dest, double now, double span) @safe pure nothrow @nogc
{
    if (fade == dest)
    {
        fadedAt = double.nan;
        return;
    }
    const since = fadedAt == fadedAt ? now - fadedAt : 0;
    fade = dest + (fade - dest) * exp(-since / fadeTimeConstant);
    if (abs(fade - dest) * abs(span) < fadeRest)
    {
        fade = dest;
        fadedAt = double.nan;
    }
    else
        fadedAt = now;
}

private immutable string endText = "A weekend cabin on the north shore, twenty minutes from the ferry. Sleeps six, with "
    ~ "a wood stove, no reception to speak of, and a rowing boat you’re welcome to borrow. Bring boots: the path "
    ~ "down to the water is steep, and the nearest shop is back across on the mainland.";
private immutable string rtlText = "بدأت الرحلة في الصباح الباكر، وكانت الطريق إلى الساحل طويلة، لكن المناظر "
    ~ "على جانبيها جعلتنا ننسى التعب تماما حتى وصلنا إلى الميناء القديم. هناك جلسنا على الرصيف نشرب الشاي ونراقب "
    ~ "القوارب وهي تعود محملة بالصيد، ثم مشينا في الأزقة الضيقة حتى غابت الشمس.";
private immutable string pathText = "~/Projects/atlas/packages/renderer/src/text/layout/line-breaker.test.ts";

/// The Ellipsis page.
final class Ellipsis : Page
{
    private Paragraph end_, rtl_, path_;
    private Label label_;
    private TailWidths tails_;
    private bool ready_;
    private Slider width_ = Slider("Width", defaultTextWidth, minTextWidth, maxTextWidthLimit);
    private Slider lines_ = Slider("Lines", defaultLines, 1, maxLinesLimit);
    private double requested_ = defaultTextWidth;
    private bool open_;
    private double fade_ = 0, fadedAt_ = double.nan;
    private HitBox link_;
    private double scroll_ = 0;

    string name() => "Ellipsis";
    string blurb() => "End, right-to-left and middle truncation, and a “… more” link, cut before painting.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style copy() => Style(Family.sans, 16);

    private void prepare(Kit kit)
    {
        kit.prepare(end_, endText, copy);
        kit.prepare(rtl_, rtlText, copy);
        kit.prepare(path_, pathText, copy);
        label_ = makeLabel(path_);
        tails_.ellipsis = kit.width("…", copy);
        tails_.space = kit.width(" ", copy);
        tails_.more = kit.width("… more", copy);
        tails_.less = tails_.space + kit.width("less", copy);
        ready_ = true;
    }

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
            prepare(kit);
        const ink = rgb(0x1e1a18), muted = rgb(0x6e655f), accent = rgb(0x955f3b), rule = rgb(0xd8cec3),
            panel = rgb(0xfffdf9);

        // Geometry (`ellipsis.model.ts:121-126`).
        const margin = f.width <= narrowViewport ? narrowPageMarginX : pageMarginX;
        const pageWidth = min(pageMaxWidth, f.width - margin * 2);
        const maxText = min(maxTextWidthLimit, pageWidth - cardPadX * 2);
        const textWidth = min(requested_, maxText);
        width_.min = min(minTextWidth, maxText);
        width_.max = maxText;
        width_.value = textWidth;
        const maxLines = cast(size_t) lines_.value;
        const w = cast(float) textWidth;

        // Layout: every card, and both states of the link row.
        const t0 = MonoTime.currTime;
        // A cut fragment fits by the width it is drawn at (`draw` below).
        alias drawn = (ref const Prepared p, in LineRange r) => kit.drawnWidth(lineText(p, r), copy);
        const clampEnd = layoutClamp!drawn(end_, w, maxLines, tails_);
        const clampRtl = layoutClamp!drawn(rtl_, w, maxLines, tails_);
        const middle = layoutMiddle!drawn(path_, label_, w, tails_);
        const closed = layoutMore!drawn(end_, w, maxLines, false, tails_);
        const open = layoutMore!drawn(end_, w, maxLines, true, tails_);
        f.layoutMicros += (MonoTime.currTime - t0).total!"nsecs" / 1000.0;

        stepFade(fade_, fadedAt_, open_ ? 1 : 0, f.time, open.height - closed.height);
        f.animating |= fadedAt_ == fadedAt_;

        const x0 = f.x + (f.width - pageWidth) / 2;
        double y = f.y + 32 - scroll_;
        kit.fill(f.x, f.y, f.width, f.height, rgb(0xf5f2ec));
        kit.text("DEMO", Style(Family.mono, 12, 400, false, 12 * 0.08), x0, y + 12, accent);
        y += 14.4 + 8;
        kit.text("Ellipsis", Style(Family.serif, 30, 700), x0, y + 26, ink);
        y += 32.4 + 10;
        kit.text("Text cut to fit, with the cut worked out before anything is painted.", copy, x0,
            kit.baselineIn(y, 23.2, copy), muted);
        y += 23.2 + 20;
        const half = (pageWidth - 28) / 2;
        width_.draw(kit, cast(int) x0, cast(int) y, cast(int) half, ink, accent, format!"%.0fpx"(textWidth));
        lines_.draw(kit, cast(int) (x0 + half + 28), cast(int) y, cast(int) half, ink, accent,
            format!"%s"(maxLines));
        y += 36 + 6;

        const labelStyle = Style(Family.mono, 12);
        const left = x0 + cardPadX;
        // A row: its label, then a card around a box `h` tall; returns the box's top.
        double row(string label, double h)
        {
            y += 18;
            kit.text(label, labelStyle, x0, kit.baselineIn(y, 15.6, labelStyle), muted);
            y += 15.6 + 6;
            const cardH = h + cardPadY * 2;
            kit.rounded(x0, y, textWidth + cardPadX * 2, cardH, 14, rule);
            kit.rounded(x0 + 1, y + 1, textWidth + cardPadX * 2 - 2, cardH - 2, 13, panel);
            const top = y + cardPadY;
            y += cardH;
            return top;
        }
        float base(double top, size_t i) => kit.baselineIn(top + i * lineHeight, lineHeight, copy);
        // A cut fragment, drawn on its own as `drawn` measured it; a whole line, as the paragraph laid it.
        void draw(ref const Paragraph p, in LineRange line, bool cut, double x, float baseline, vec4 c)
        {
            if (cut)
                kit.text(lineText(p, line), copy, cast(float) x, baseline, c);
            else
                kit.drawLine(p, line, cast(float) x, baseline, c);
        }

        // 1. End.
        {
            const top = row("End", clampEnd.height);
            foreach (i, line; clampEnd.lines)
                draw(end_, line, clampEnd.lastCut && i + 1 == clampEnd.lines.length, left, base(top, i), ink);
            if (clampEnd.truncated)
                kit.text("…", copy, left + clampEnd.lastAdvance, base(top, clampEnd.lines.length - 1), ink);
        }
        // 2. End, right to left: lines hang from the right edge, the ellipsis ends them on the left.
        {
            const top = row("End, right-to-left", clampRtl.height);
            const right = left + textWidth;
            foreach (i, line; clampRtl.lines)
                draw(rtl_, line, clampRtl.lastCut && i + 1 == clampRtl.lines.length, right - line.width,
                    base(top, i), ink);
            if (clampRtl.truncated)
                kit.text("…", copy, right - clampRtl.lastAdvance - tails_.ellipsis,
                    base(top, clampRtl.lines.length - 1), ink);
        }
        // 3. Middle.
        {
            const top = row("Middle, preserving /", lineHeight);
            const b = base(top, 0);
            draw(path_, middle.head, !middle.whole, left, b, ink);
            if (!middle.whole)
            {
                kit.text("…", copy, left + middle.headAdvance, b, ink);
                draw(path_, middle.tail, true, left + middle.headAdvance + tails_.ellipsis, b, ink);
            }
        }
        // 4. Expandable: kept lines stay; the closed and the open layer cross-fade under a growing clip.
        {
            const boxH = closed.height + (open.height - closed.height) * fade_;
            const top = row("Expandable", boxH);
            const kept = closed.linkLine >= 0 ? cast(size_t) closed.linkLine : closed.lines.length;
            kit.clip(x0, top - 6, textWidth + cardPadX * 2, boxH + 12);
            foreach (i; 0 .. kept)
                kit.drawLine(end_, closed.lines[i], cast(float) left, base(top, i), ink);
            link_ = HitBox.init;
            const hover = (HitBox r) => r.contains(f.pointerX, f.pointerY);
            if (closed.linkLine >= 0)
            {
                const a = 1 - fade_, b = base(top, kept);
                const cut = closed.lines[kept];
                const seam = expandSeam(fade_, kept < open.lines.length && cut.end <= open.lines[kept].end,
                    closed.linkCut);
                if (seam.drawCut)
                    draw(end_, cut, closed.linkCut, left, b, seam.cutFullInk ? ink : fade(ink, a));
                if (a > 0.001)
                {
                    kit.text("…", copy, left + closed.linkAdvance, b, fade(ink, a));
                    link_ = drawLink(kit, "more", left + closed.linkAdvance + tails_.ellipsis + tails_.space,
                        top + kept * lineHeight, b, fade(accent, a), !open_);
                }
                foreach (i; kept .. open.lines.length)
                {
                    const ob = base(top, i);
                    LineRange line = open.lines[i];
                    double lx = left;
                    if (i == kept && seam.openFromCut)
                    {
                        // The rest of the open line, after the cut, as the paragraph laid it.
                        lx += cut.width + (endsAtSpace(end_, cut) ? tails_.space : 0);
                        line.start = cut.end;
                    }
                    if (fade_ > 0.001)
                        kit.drawLine(end_, line, cast(float) lx, ob, fade(ink, fade_));
                    if (cast(ptrdiff_t) i == open.linkLine && fade_ > 0.001)
                    {
                        const lead = open.lines[i].width > 0 ? tails_.space : 0;
                        const r = drawLink(kit, "less", left + open.linkAdvance + lead, top + i * lineHeight, ob,
                            fade(accent, fade_), open_);
                        if (open_)
                            link_ = r;
                    }
                }
            }
            if (hover(link_))
                f.cursor = Affordance.activate;
            kit.clip(f.x, f.y, f.width, f.height);
        }
        const contentBottom = y + scroll_ + 48;
        scroll_ = max(0.0, min(scroll_, contentBottom - (f.y + f.height)));
    }

    // An underlined link; returns its hit box when `live`.
    private HitBox drawLink(Kit kit, string label, double x, double top, float baseline, vec4 c, bool live)
    {
        const w = kit.text(label, copy, x, baseline, c);
        kit.fill(x, baseline + 2, w, 1, c);
        return live ? HitBox(x, top, w, lineHeight) : HitBox.init;
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in PointerEvent p) {
                if (width_.event(p))
                    requested_ = width_.value;
                lines_.event(p);
                if (p.action == PointerAction.press && link_.contains(p.pos.x, p.pos.y))
                    open_ = !open_;
            },
            (in WheelEvent w) { scroll_ += w.exactY * 40; },
            (in _) {},
        );
    }
}

/// How the expandable row paints the line its closed layer cuts.
package struct ExpandSeam
{
    /// The closed layer's cut line is painted, at full ink where the open layer shares it.
    bool drawCut, cutFullInk;
    /// The open layer's line starts after the cut, the cut's ink standing for its start.
    bool openFromCut;
}

/**
The expandable row's seam at expansion `fade` (0 closed, 1 open). The
open line at the cut starts with the cut's text when `prefix`; the two
layers share that ink only where they draw the same glyphs in the same
place: a whole closed line (`!cutFragment`) is the open line's start as
the paragraph laid it, but a fragment shaped on its own is not (a kerned
pair across its end). Once open, the open line paints whole.
*/
package ExpandSeam expandSeam(double fade, bool prefix, bool cutFragment) @safe pure nothrow @nogc
{
    const shared_ = prefix && !cutFragment;
    if (fade >= 1)
        return ExpandSeam(false, false, false);
    return ExpandSeam(true, shared_, shared_);
}

version (unittest)
{
    // A 5 px-per-scalar font (ideographs and emoji 10).
    private Font fixedFont(ref TextEngine e) @safe nothrow @nogc
        => Font(FontStack(e.fixedFace(500).value), 10);

    // A fragment's width as `Kit.drawnWidth` measures it: prepared on its own.
    private struct Drawn
    {
        TextEngine* engine;
        Font font;
        Prepared scratch;

        float opCall(ref const Prepared p, in LineRange r) @safe
        {
            LineRange line;
            assert(prepare(*engine, scratch, lineText(p, r), font).hasValue);
            return nextLine(scratch, float.infinity, Cursor.init, line) ? line.width : 0;
        }
    }
}

@("ellipsis.fillLine.cutsBetweenClusters")
@safe unittest
{
    auto e = new TextEngine;
    const font = fixedFont(*e);
    Prepared p;
    assert(prepare(*e, p, "alpha beta gamma", font).hasValue);
    auto d = Drawn(e, font);
    alias drawn = (ref const Prepared q, in LineRange r) => d(q, r);
    // Room for "alpha " and "be": the word that does not fit breaks inside.
    const cut = fillLine!drawn(p, Cursor.init, 40, 5);
    assert(lineText(p, cut.line) == "alpha be");
    assert(cut.line.width == 40 && cut.advance == 40);
    // Room for "alpha" and its space only: the space is counted, nothing more fits.
    const spaced = fillLine!drawn(p, Cursor.init, 32, 5);
    assert(lineText(p, spaced.line) == "alpha" && spaced.line.width == 25 && spaced.advance == 30);
    // No room for one cluster: nothing.
    assert(fillLine!drawn(p, Cursor.init, 3, 5).line.end == Cursor.init);
}

@("ellipsis.layoutClamp.tail")
@safe unittest
{
    auto e = new TextEngine;
    const font = fixedFont(*e);
    Prepared p;
    assert(prepare(*e, p, "one two three four five six", font).hasValue);
    auto d = Drawn(e, font);
    alias drawn = (ref const Prepared q, in LineRange r) => d(q, r);
    alias layoutClamp = .layoutClamp!drawn;
    TailWidths t = { ellipsis: 5, space: 5 };
    // Lines at 50: "one two" (35), "three four" (50), "five six".
    const c = layoutClamp(p, 50, 2, t);
    assert(c.truncated && c.height == 48 && c.lines.length == 2);
    assert(lineText(p, c.lines[0]) == "one two");
    // "three four" leaves no room for the ellipsis: cut to "three fou".
    assert(lineText(p, c.lines[1]) == "three fou" && c.lastAdvance == 45 && c.lastCut);
    // Room enough: the line keeps its own break.
    const wide = layoutClamp(p, 60, 1, t);
    assert(lineText(p, wide.lines[0]) == "one two" && wide.lastAdvance == 35);
    // Everything fits: no ellipsis.
    assert(!layoutClamp(p, 1000, 3, t).truncated);
}

@("ellipsis.layoutMiddle.keepsFileName")
@safe unittest
{
    auto e = new TextEngine;
    const font = fixedFont(*e);
    Prepared p;
    assert(prepare(*e, p, "~/src/text/line-breaker.ts", font).hasValue);
    auto d = Drawn(e, font);
    alias drawn = (ref const Prepared q, in LineRange r) => d(q, r);
    alias layoutMiddle = .layoutMiddle!drawn;
    const label = makeLabel(p);
    assert(label.starts.length == 26 && label.nameStart == 10);
    TailWidths t = { ellipsis: 5, space: 5 };
    assert(layoutMiddle(p, label, 1000, t).whole);
    // Room 95: "/line-breaker.ts" (80) fits; the head fills the 15 left: "~/s".
    const m = layoutMiddle(p, label, 100, t);
    assert(!m.whole && lineText(p, m.tail) == "/line-breaker.ts");
    assert(lineText(p, m.head) == "~/s" && m.headAdvance == 15);
    // Room 55: the name does not fit; the longest suffix within 27.5 px does: "er.ts".
    const n = layoutMiddle(p, label, 60, t);
    assert(lineText(p, n.tail) == "er.ts" && lineText(p, n.head) == "~/src/");
}

// A label's cut points are its grapheme clusters, whatever shaping joins:
// Noto Sans kerns "AV", which a line never breaks inside, yet a suffix may
// start at the "V". The kept suffix is as wide as it is shaped alone.
@("ellipsis.makeLabel.everyGraphemeOfAKernedLabel")
@system unittest
{
    import std.file : exists, read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.test_runner.skip : skipTest;

    const dir = environment.get("SPARKLES_FONTS_PATH", "");
    const path = buildPath(dir, "NotoSans.ttf");
    if (!dir.length || !exists(path))
        return skipTest("no $SPARKLES_FONTS_PATH/NotoSans.ttf");
    auto e = new TextEngine;
    const font = Font(FontStack(e.openFace(cast(immutable(ubyte)[]) read(path), 0).value), 16);
    assert(e.width(font, "AV") < e.width(font, "A") + e.width(font, "V"), "Noto Sans kerns AV");
    Prepared p;
    enum text = "~/AV/WAVAVAVE.ts";
    assert(prepare(*e, p, text, font).hasValue);
    const label = makeLabel(p);
    assert(label.starts.length == text.length && label.nameStart == 4);
    foreach (i, at; label.starts)
        assert(p.clusterStart(at.segment, at.cluster) == i, "a start per grapheme, in order");

    auto d = Drawn(e, font);
    alias drawn = (ref const Prepared q, in LineRange r) => d(q, r);
    TailWidths t = { ellipsis: e.width(font, "…"), space: e.width(font, " ") };
    foreach (w; 40 .. 140)
    {
        const m = layoutMiddle!drawn(p, label, w, t);
        if (m.whole)
            continue;
        // Head and tail fit by the widths they are drawn at.
        assert(m.tailAdvance == d(p, m.tail) && m.headAdvance == d(p, m.head));
        assert(m.headAdvance + t.ellipsis + m.tailAdvance <= w + fitTolerance);
    }
}

// A line cut inside what shaping joins: room for "A" but not the kerned
// "AV" keeps the "A", rather than nothing, as the wrap walker would give
// (it never breaks inside the pair); and every cut of "baffle office",
// where Noto Sans may join letters, fits by the glyphs it is drawn with.
@("ellipsis.fillLine.cutsInsideShapingJoins")
@system unittest
{
    import std.file : exists, read;
    import std.path : buildPath;
    import std.process : environment;
    import sparkles.test_runner.skip : skipTest;

    const dir = environment.get("SPARKLES_FONTS_PATH", "");
    const path = buildPath(dir, "NotoSans.ttf");
    if (!dir.length || !exists(path))
        return skipTest("no $SPARKLES_FONTS_PATH/NotoSans.ttf");
    auto e = new TextEngine;
    const font = Font(FontStack(e.openFace(cast(immutable(ubyte)[]) read(path), 0).value), 16);
    auto d = Drawn(e, font);
    alias drawn = (ref const Prepared q, in LineRange r) => d(q, r);
    Prepared p;
    assert(prepare(*e, p, "AVE", font).hasValue);
    const a = e.width(font, "A"), av = e.width(font, "AV");
    assert(av < a + e.width(font, "V"), "Noto Sans kerns AV");
    const cut = fillLine!drawn(p, Cursor.init, (a + av) / 2, 4);
    assert(lineText(p, cut.line) == "A" && cut.advance == a);

    assert(prepare(*e, p, "baffle office", font).hasValue);
    foreach (room; 10 .. 100)
    {
        const c = fillLine!drawn(p, Cursor.init, room, e.width(font, " "));
        assert(c.line.width == d(p, c.line), "fitted as drawn");
        assert(c.line.width <= room + fitTolerance);
    }
}

@("ellipsis.layoutMore.states")
@safe unittest
{
    auto e = new TextEngine;
    const font = fixedFont(*e);
    Prepared p;
    assert(prepare(*e, p, "one two three four five six", font).hasValue);
    auto d = Drawn(e, font);
    alias drawn = (ref const Prepared q, in LineRange r) => d(q, r);
    alias layoutMore = .layoutMore!drawn;
    TailWidths t = { ellipsis: 5, space: 5, more: 30, less: 25 };
    const closed = layoutMore(p, 50, 2, false, t);
    assert(closed.linkLine == 1 && closed.height == 48);
    // "three four" leaves no room for "… more": cut where 20 px of it fit.
    assert(lineText(p, closed.lines[1]) == "thre" && closed.linkAdvance == 20);
    // Open: "five six" (40) leaves no room for "less" (25): it takes a line of its own.
    const open = layoutMore(p, 50, 2, true, t);
    assert(open.lines.length == 4 && open.linkLine == 3 && open.height == 96);
    assert(lineText(p, open.lines[3]) == "");
    // A paragraph within its lines has no link.
    assert(layoutMore(p, 1000, 2, false, t).linkLine == -1);
}

@("ellipsis.stepFade.decays")
@safe pure nothrow @nogc unittest
{
    double fade = 0, at = double.nan;
    stepFade(fade, at, 1, 10, 100); // the first frame starts the clock
    assert(fade == 0 && at == 10);
    stepFade(fade, at, 1, 10.060, 100); // one time constant: 63% of the way
    assert(abs(fade - (1 - exp(-1.0))) < 1e-9);
    stepFade(fade, at, 1, 11, 100); // within 0.05 px: rests
    assert(fade == 1 && at != at);
}

@("pages.ellipsis.expandSeam")
@safe pure nothrow @nogc unittest
{
    // Settled open: no seam, whatever the closed layer cut (a kerned `AV`
    // split by the cut paints whole).
    static immutable bool[2] both = [false, true];
    foreach (prefix; both)
        foreach (fragment; both)
            assert(expandSeam(1, prefix, fragment) == ExpandSeam(false, false, false));
    // Mid-way, a whole closed line is the open line's start: one ink.
    assert(expandSeam(0.5, true, false) == ExpandSeam(true, true, true));
    // A fragment shaped on its own cross-fades with the whole open line.
    assert(expandSeam(0.5, true, true) == ExpandSeam(true, false, false));
    // Closed: the cut line, faded by nothing but `1 - fade`.
    assert(expandSeam(0, false, true) == ExpandSeam(true, false, false));
}
