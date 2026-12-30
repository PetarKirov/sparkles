/**
Justification Comparison (pretext `pages/demos/justification-comparison.ts`,
`.ui.ts`, `.html`): three columns of the same four paragraphs, justified
three ways, with the rivers each leaves marked in red and its spacing
measured underneath.

$(OL
    $(LI Greedy, as CSS `text-align: justify` sets it: `nextLine` line by
    line, every line but the last justified by `lineRuns`.)
    $(LI Greedy with words hyphenated by American English patterns
    (`PrepareOptions.hyphenation`), displayed as pretext's canvas column
    does (lines under 60 % of the width stay ragged).)
    $(LI Optimal: `sparkles:text-layout`'s Knuth–Plass breaker (TeX's
    demerits on base's exact solver), or, with "pretext's DP scoring"
    ticked, pretext's own dynamic programme and badness.)
)
Columns are 200–600 px (default 364), serif 15 px on a 24 px line, 12 px
padding, paragraphs 14.4 px apart. Pretext reads the CSS column's spaces
back from the DOM; here every column is laid out and painted by text-layout,
and hovering an optimal line shows its ratio, badness and demerits.

Pretext's three columns sit in one flex row that never wraps or shrinks: in
a narrow window the page scrolls sideways. Here nothing leaves the window:
the controls wrap as pretext's do, the columns wrap into centred rows (the
page scrolls down), the title wraps, and a column never outgrows the page.
The lines are laid out again only when the width or the scoring changes.
*/
module pages.justification;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.uni : toUpper;

import sparkles.input : Event, match, PointerAction, PointerEvent, WheelEvent;
import sparkles.shaders : v4, vec4;
import sparkles.text_layout;

import kit;
import pages.justification_model;

// A checkbox drawn in pixels, as the page's `<input type=checkbox>`.
private struct Check
{
    bool on;
    HitBox box;

    // Draws at `x` centred on `mid`; returns its width.
    double draw(Kit kit, double x, double mid, string label, vec4 accent, vec4 labelColour)
    {
        const top = mid - 6.5;
        if (on)
        {
            kit.rounded(x, top, 13, 13, 2.5, accent);
            static immutable double[2][6] tick = [[3, 6.6], [5.4, 9], [10, 3.9], [11.1, 5], [5.4, 11.2], [1.9, 7.7]];
            double[2][6] pts;
            foreach (i, q; tick)
                pts[i] = [x + q[0], top + q[1]];
            kit.polygon(pts[], rgb(0xffffff));
        }
        else
        {
            kit.rounded(x, top, 13, 13, 2.5, rgb(0x767676));
            kit.rounded(x + 1, top + 1, 11, 11, 1.8, rgb(0xffffff));
        }
        const st = Style(Family.sans, 11, 500, false, 0.5);
        const w = kit.text(label, st, x + 13 + 8, mid + 4, labelColour);
        box = HitBox(x - 2, mid - 10, 13 + 8 + w + 4, 20);
        return 13 + 8 + w;
    }
}

final class Justification : Page
{
    private Paragraph[paragraphs.length] plain_, hyphenated_;
    private Paragraph title_, subtitle_;
    // One breaker a paragraph: each keeps its paragraph lowered across widths.
    private OptimalBreaker[paragraphs.length] breakers_;
    private bool ready_;
    private float normalSpace_ = 0;
    private Slider slider_ = Slider("", 364, 200, 600, 1);
    private Check indicators_ = Check(true), pretextScoring_;
    private double scrollY_ = 0, shotScroll_ = 0;
    private int frames_;
    // The columns' lines, kept until the width or the scoring changes.
    private ModelLine[][paragraphs.length] css_, hyphen_, optimal_;
    private double[3] micros_ = 0;
    private float laidWidth_ = float.nan;
    private bool laidScoring_;

    string name() => "Justification";
    string blurb() => "Greedy, hyphenated and Knuth–Plass justification side by side, rivers marked.";
    string credit() => "Pretext demo by Maxwell Ingham (@somnai_dreams)";

    private static Style body() => Style(Family.serif, fontSize);
    private static Style titleStyle() => Style(Family.serif, 32, 300, false, -0.5);
    private static Style subtitleStyle() => Style(Family.sans, 13);

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
        {
            foreach (i, text; paragraphs)
            {
                kit.prepare(plain_[i], text, body);
                kit.prepare(hyphenated_[i], text, body, PrepareOptions(hyphenation: englishHyphenation(*kit.engine)));
            }
            kit.prepare(title_, "Justification Algorithms Compared", titleStyle);
            kit.prepare(subtitle_, "Visualizes typography rivers, spacing variance, and how hyphenation and global "
                ~ "line-breaking change justified text.", subtitleStyle);
            normalSpace_ = kit.width(" ", body);
            ready_ = true;
            // Screenshots cannot scroll: `JUSTIFICATION_SCROLL=<px>` starts scrolled.
            import std.conv : to;
            import std.process : environment;
            shotScroll_ = environment.get("JUSTIFICATION_SCROLL", "0").to!double;
        }
        if (frames_++ < 10 && shotScroll_ > 0) // the window settles over its first frames
            scrollY_ = shotScroll_;
        const ink = rgb(0x2a2520), muted = rgb(0x8a7f70), accent = rgb(0x5a4f40);
        kit.fill(f.x, f.y, f.width, f.height, rgb(0xfaf8f5));

        // The page: at most 1140 px wide, padded 32 24 80, centred; scrolls down.
        const pageWidth = min(1140.0, f.width);
        const x0 = f.x + (f.width - pageWidth) / 2 + 24;
        const width = pageWidth - 48;
        double y = f.y + 32 - scrollY_;

        // A column never outgrows the page: narrower than the slider's width,
        // all three are laid out at the page's (as CSS's `max-width: 100%`),
        // and no narrower than `minColumnWidth`.
        const colWidth = columnWidth(slider_.value, width);
        const inner = colWidth - pad * 2;

        // Layout: the three columns' lines, timed one by one, and kept until
        // the width or the scoring changes.
        if (colWidth != laidWidth_ || pretextScoring_.on != laidScoring_)
        {
            // The breakers' first call allocates their storage: warm them once,
            // so the time shown is a layout's, not first-touch allocation's.
            if (laidWidth_ != laidWidth_)
                foreach (i; 0 .. paragraphs.length)
                    layoutKnuthPlass(breakers_[i], hyphenated_[i], inner, normalSpace_);
            auto t = MonoTime.currTime;
            double lap()
            {
                const now = MonoTime.currTime;
                const us = (now - t).total!"nsecs" / 1000.0;
                t = now;
                return us;
            }
            foreach (i; 0 .. paragraphs.length)
                css_[i] = layoutGreedy(plain_[i], inner, normalSpace_);
            micros_[0] = lap();
            foreach (i; 0 .. paragraphs.length)
                hyphen_[i] = layoutGreedy(hyphenated_[i], inner, normalSpace_);
            micros_[1] = lap();
            foreach (i; 0 .. paragraphs.length)
                optimal_[i] = pretextScoring_.on ? layoutPretextOptimal(hyphenated_[i], inner, normalSpace_)
                    : layoutKnuthPlass(breakers_[i], hyphenated_[i], inner, normalSpace_);
            micros_[2] = lap();
            f.layoutMicros += micros_[0] + micros_[1] + micros_[2];
            laidWidth_ = colWidth;
            laidScoring_ = pretextScoring_.on;
        }

        // The title and subtitle, wrapped and centred line by line.
        y += centred(kit, title_, titleStyle, x0, y, width, 38.4, rgb(0x1a1714)) + 8;
        y += centred(kit, subtitle_, subtitleStyle, x0, y, width, 18.2, muted) + 20;

        // Controls: a centred row that wraps (flex-wrap), its items 16 px apart.
        {
            const label = Style(Family.sans, 11, 500, false, 0.5);
            const value = Style(Family.sans, 13, 600);
            const widthText = format!"%dpx"(cast(int) colWidth);
            enum gap = 16.0, rowHeight = 36.0;
            const double[5] widths = [kit.width("COLUMN WIDTH", label), 220,
                max(42.0, kit.width(widthText, value)), 13 + 8 + kit.width("TOGGLE RED VISUALIZERS", label),
                13 + 8 + kit.width("PRETEXT'S DP SCORING", label)];
            size_t first;
            while (first < widths.length)
            {
                double rowW = widths[first];
                size_t end = first + 1;
                while (end < widths.length && rowW + gap + widths[end] <= width)
                    rowW += gap + widths[end++];
                double x = x0 + max(0.0, (width - rowW) / 2);
                const mid = y + 18;
                foreach (item; first .. end)
                {
                    final switch (item)
                    {
                    case 0:
                        kit.text("COLUMN WIDTH", label, x, mid + 4, muted);
                        break;
                    case 1:
                        slider_.draw(kit, cast(int) x, cast(int) (mid - 24), 220, accent, accent, "");
                        break;
                    case 2:
                        kit.text(widthText, value, x, mid + 4.5, accent);
                        break;
                    case 3:
                        indicators_.draw(kit, x, mid, "TOGGLE RED VISUALIZERS", accent, muted);
                        break;
                    case 4:
                        pretextScoring_.draw(kit, x, mid, "PRETEXT'S DP SCORING", accent, muted);
                        break;
                    }
                    x += widths[item] + gap;
                }
                y += rowHeight; // its 16 px gap included: the items are about 20 px tall
                first = end;
            }
            y += 24;
        }

        // The columns, 24 px apart, as many to a row as fit, each row centred
        // (pretext's flex row would overflow sideways; here it wraps).
        const perRow = max(1, min(3, cast(int) ((width + 24) / (colWidth + 24))));
        const optimalDesc = pretextScoring_.on
            ? "Pretext's dynamic programme: cubic badness, river and tight-space penalties, with hyphenation"
            : "Optimal breaking in sparkles:text-layout: TeX's demerits on base's exact solver, with hyphenation";
        const Metrics[3] metrics = [computeMetrics(css_[], normalSpace_), computeMetrics(hyphen_[], normalSpace_),
            computeMetrics(optimal_[], normalSpace_)];
        static immutable string[3] headers = ["Greedy (CSS)", "Greedy + hyphenation", "Knuth–Plass"];
        const string[3] descs = ["Native-style justification: every line but the last stretched",
            "The same lines, with words hyphenated by American English patterns", optimalDesc];
        double bottom = y;
        HoverLine hover;
        foreach (c; 0 .. 3)
        {
            const slot = c % perRow;
            if (c && !slot)
                y = bottom + 24; // the next row starts below the tallest column
            const inRow = min(perRow, 3 - (c - slot));
            const rowWidth = inRow * colWidth + (inRow - 1) * 24.0;
            const cx = x0 + max(0.0, (width - rowWidth) / 2) + slot * (colWidth + 24.0);
            const col = c == 0 ? css_[] : c == 1 ? hyphen_[] : optimal_[];
            const p = c == 0 ? plain_[] : hyphenated_[];
            double cy = y;
            const head = Style(Family.sans, 11, 600, false, 0.8);
            kit.text(headers[c].toUpper, head, cx, kit.baselineIn(cy, 11, head), accent);
            cy += 11 + 4;
            const desc = Style(Family.sans, 11);
            Paragraph d;
            kit.prepare(d, descs[c], desc);
            cy += kit.paragraph(d, cx, cy, colWidth, 14.3, desc, rgb(0xa09888)) + 12;

            // The text box: white, a 1 px inset ring.
            double height = pad;
            foreach (i, lines; col)
                height += lines.length * lineHeight + (i + 1 < col.length ? paraGap : 0);
            height += pad;
            kit.rounded(cx, cy, colWidth, height, 3, rgb(0xe8e0d4));
            kit.rounded(cx + 1, cy + 1, colWidth - 2, height - 2, 2, rgb(0xffffff));
            double ly = cy + pad;
            foreach (i, lines; col)
            {
                foreach (ref l; lines)
                {
                    paintLine(kit, p[i], l, cx + pad, ly, c == 0, ink);
                    if (c == 2 && f.pointerX >= cx && f.pointerX < cx + colWidth && f.pointerY >= ly
                        && f.pointerY < ly + lineHeight)
                        hover = HoverLine(true, l, cx, ly);
                    ly += lineHeight;
                }
                ly += paraGap;
            }
            cy += height + 8;
            cy += metricsPanel(kit, cx, cy, colWidth, metrics[c], micros_[c]);
            bottom = max(bottom, cy);
        }
        if (hover.on)
            tooltip(kit, hover, f.x, f.x + f.width);

        const contentBottom = bottom + scrollY_ + 80;
        scrollY_ = max(0.0, min(scrollY_, contentBottom - (f.y + f.height)));
    }

    // `p` wrapped at `width` from `top`, each line centred on the column
    // `x` .. `x + width`; returns the height drawn.
    private double centred(Kit kit, ref const Paragraph p, in Style s, double x, double top, double width,
        double lineHeight, vec4 colour)
    {
        double y = top;
        LineRange line;
        for (Cursor at; nextLine(p, cast(float) width, at, line); at = line.end)
        {
            kit.drawLine(p, line, cast(float) (x + (width - line.width) / 2), kit.baselineIn(y, lineHeight, s),
                colour);
            y += lineHeight;
        }
        return y - top;
    }

    // One line, spaced as its column displays it, its rivers marked.
    private void paintLine(Kit kit, ref const Paragraph p, in ModelLine l, double x, double top, bool css, vec4 ink)
    {
        PaintOptions o;
        o.keepSpaces = true;
        // The CSS column justifies every line but the last, whatever its length.
        const justified = css ? !l.paragraphEnd : l.spacing == Spacing.justified;
        if (justified)
        {
            o.justify = l.maxWidth;
            // The column's model has already decided the line is justified
            // (pretext's columns shrink a space to a fifth of its width, past
            // the breaker's third): paint shrinks as far as it asks.
            o.spaceShrink = 1;
        }
        const space = css ? (l.spaceCount ? (l.maxWidth - l.wordWidth) / l.spaceCount : 0) : l.spaceWidth;
        const mark = riverIndicator(space, normalSpace_);
        const marks = justified && indicators_.on && mark[3] > 0;
        kit.drawLine(p, l.range, cast(float) x, kit.baselineIn(top, lineHeight, body), ink, o, null,
            (in LineRun r, float left) {
                if (!marks || r.box || r.hyphen || r.face != noFace)
                    return;
                const c = v4(mark[0], mark[1], mark[2], mark[3]);
                // Pretext's canvas columns inset each mark 1 px; the CSS overlay covers the space.
                if (css)
                    kit.fill(left, top, r.width, lineHeight, c);
                else
                    kit.fill(left + 1, top, r.width - 2, lineHeight, c);
            });
    }

    // The metrics panel under a column (ui.ts:198-294); returns its height.
    private double metricsPanel(Kit kit, double x, double y, double w, in Metrics m, double micros)
    {
        static immutable vec4[3] grades = [v4(0x2a / 255.0f, 0x8a / 255.0f, 0x4a / 255.0f, 1),
            v4(0xb8 / 255.0f, 0x70 / 255.0f, 0x20 / 255.0f, 1), v4(0xcc / 255.0f, 0x44 / 255.0f, 0x44 / 255.0f, 1)];
        const plain = rgb(0x5a4f40);
        string[6] labels;
        string[6] values;
        vec4[6] colours;
        size_t n;
        void row(string label, string value, vec4 colour)
        {
            labels[n] = label;
            values[n] = value;
            colours[n++] = colour;
        }
        row("Lines", format!"%s"(m.lineCount), plain);
        row("Avg deviation", format!"%.1f%%"(m.avgDeviation * 100), grades[quality(m.avgDeviation)]);
        row("Max deviation", format!"%.1f%%"(m.maxDeviation * 100), grades[quality(m.maxDeviation / 2)]);
        row("River spaces", format!"%s"(m.riverCount), grades[m.riverCount > 0 ? 2 : 0]);
        if (m.demerits == m.demerits)
            row("Demerits", format!"%.0f"(m.demerits), plain);
        row("Layout", format!"%.0f µs"(micros), plain);
        const h = 16 + n * 16.5;
        kit.rounded(x, y, w, h, 3, rgb(0xf5f2ed));
        const label = Style(Family.sans, 11), value = Style(Family.sans, 11, 600);
        foreach (i; 0 .. n)
        {
            const base = kit.baselineIn(y + 8 + i * 16.5, 16.5, label);
            kit.text(labels[i], label, x + 10, base, rgb(0x8a7f70));
            kit.textRight(values[i], value, x + w - 10, base, colours[i]);
        }
        return h;
    }

    // What a hovered optimal line cost.
    private void tooltip(Kit kit, in HoverLine h, double left, double right)
    {
        const l = h.line;
        string text;
        const space = l.spacing == Spacing.justified ? l.spaceWidth : normalSpace_;
        const spacing = format!"space %.1fpx (%+.0f%%)"(space, (space / normalSpace_ - 1) * 100);
        if (l.ratio == l.ratio)
            text = format!"ratio %+.2f · badness %.0f · demerits %.0f · %s"(l.ratio, l.badness, l.demerits, spacing);
        else
            text = spacing;
        const st = Style(Family.sans, 11, 500);
        const w = kit.width(text, st) + 16;
        // Kept inside the window, however narrow.
        const x = max(left + 4, min(h.x + 8, right - 4 - w)), y = h.top + lineHeight + 2;
        kit.shadow(x, y, w, 22, 4, 8, 0, rgb(0x000000, 0.18), 0, 2);
        kit.rounded(x, y, w, 22, 4, rgb(0x2a2520));
        kit.text(text, st, x + 8, y + 15, rgb(0xf5f2ed));
        kit.fill(h.x + 1, h.top, 2, lineHeight, rgb(0x5a4f40, 0.6));
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in PointerEvent p) {
                if (slider_.event(p))
                    return;
                if (p.action != PointerAction.press)
                    return;
                if (indicators_.box.contains(p.pos.x, p.pos.y))
                    indicators_.on = !indicators_.on;
                else if (pretextScoring_.box.contains(p.pos.x, p.pos.y))
                    pretextScoring_.on = !pretextScoring_.on;
            },
            (in WheelEvent w) {
                scrollY_ += w.exactY * 40;
            },
            (in _) {},
        );
    }
}

private struct HoverLine
{
    bool on;
    ModelLine line;
    double x = 0, top = 0;
}
