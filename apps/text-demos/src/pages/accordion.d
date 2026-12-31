/**
Accordion (pretext `pages/demos/accordion.ts`): sections that open and close
with an animated height, the height of each computed from its prepared text
alone: no measuring pass, no FLIP.

Copy is 16 px sans on a 26 px line, 20 px side padding, 18 px under; the page
is at most 780 px wide. One section opens at a time; heights tween over
180 ms on CSS's `ease`, retargeted mid-flight; the chevron turns with them.
*/
module pages.accordion;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;
import std.math : cos, sin, PI;

import sparkles.input : Event, match, PointerAction, PointerEvent, WheelEvent;
import sparkles.text_layout;

import kit;
import sparkles.shaders : vec4;

private struct Item
{
    string title, text;
}

private immutable Item[4] items = [
    Item("Section 1", "Mina cut the release note to three crisp lines, then realized the support caveat still "
        ~ "needed one more sentence before it could ship without surprises."),
    Item("Section 2", "The handoff doc now reads like a proper morning checklist instead of a diary entry. "
        ~ "Restart the worker, verify the queue drains, and only then mark the incident quiet. If the backlog "
        ~ "grows again, page the same owner instead of opening a new thread."),
    Item("Section 3", "We learned the hard way that a giant native scroll range can dominate everything else. "
        ~ "The bug looked like DOM churn, then like pooling, then like rendering pressure, until the repros were "
        ~ "stripped down enough to show the real limit. That changed the fix completely: simplify the DOM, keep "
        ~ "virtualization honest, and stop hiding the worst-case path behind caches that only make the common "
        ~ "frame look cheaper."),
    Item("Section 4", "AGI 春天到了. بدأت الرحلة 🚀 and the long URL is "
        ~ "https://example.com/reports/q3?lang=ar&mode=full. Nora wrote “please keep 10 000 rows visible,” "
        ~ "Mina replied “trans­atlantic labels are still weird.”"),
];

private enum copyLineHeight = 26.0, copyPadX = 20.0, copyPadBottom = 18.0, headerHeight = 58.0;
private enum duration = 0.18;

/// A height that tweens to its target, retargetable mid-flight.
private struct Tween
{
    double from = 0, to = 0, start = -1;

    double at(double now) const
    {
        if (start < 0)
            return to;
        const t = (now - start) / duration;
        return t >= 1 ? to : from + (to - from) * ease(t);
    }

    void target(double value, double now)
    {
        if (value == to)
            return;
        from = at(now);
        to = value;
        start = now;
    }

    bool moving(double now) const => start >= 0 && now - start < duration;
}

final class Accordion : Page
{
    private Paragraph[items.length] prepared_;
    private bool ready_;
    private size_t open_ = 0;
    private Tween[items.length] heights_;
    private Tween[items.length] turns_;
    private HitBox[items.length] headers_;
    private double scroll_ = 0;

    string name() => "Accordion";
    string blurb() => "Animated expand & collapse; every height computed from prepared text.";
    string credit() => "Pretext demo by Cheng Lou";

    private static Style copy() => Style(Family.sans, 16);

    void paint(ref Frame f)
    {
        auto kit = f.kit;
        if (!ready_)
        {
            foreach (i, ref it; items)
                kit.prepare(prepared_[i], it.text, copy);
            ready_ = true;
            foreach (i; 0 .. items.length)
            {
                heights_[i].start = turns_[i].start = -1;
                turns_[i].to = i == open_ ? 1 : 0;
            }
        }
        const narrow = f.width <= 640;
        const pageWidth = min(780.0, f.width - (narrow ? 10 : 16) * 2);
        const copyWidth = pageWidth - copyPadX * 2;
        const x0 = f.x + (f.width - pageWidth) / 2;
        double y = f.y + 32 - scroll_;

        kit.fill(f.x, f.y, f.width, f.height, rgb(0xf5f2ec));
        const ink = rgb(0x1e1a18), muted = rgb(0x6e655f), accent = rgb(0x955f3b), rule = rgb(0xd8cec3);
        kit.text("DEMO", Style(Family.mono, 12, 400, false, 12 * 0.08), x0, y + 12, accent);
        y += 22;
        kit.text("Finally sane accordion", Style(Family.serif, 30, 700), x0, y + 28, ink);
        y += 42;
        kit.text("The section heights have been calculated without measuring the DOM and without CSS hacks.",
            Style(Family.sans, 16), x0, y + 18, muted);
        y += 44;

        // Layout: one count per section at the copy width.
        const t0 = MonoTime.currTime;
        LayoutMetrics[items.length] metrics;
        foreach (i; 0 .. items.length)
            metrics[i] = layout(prepared_[i], cast(float) copyWidth, copyLineHeight);
        f.layoutMicros += (MonoTime.currTime - t0).total!"nsecs" / 1000.0;

        foreach (i; 0 .. items.length)
        {
            heights_[i].target(i == open_ ? metrics[i].height + copyPadBottom : 0, f.time);
            turns_[i].target(i == open_ ? 1 : 0, f.time);
            f.animating |= heights_[i].moving(f.time) || turns_[i].moving(f.time);
        }

        // The panel.
        double total = 0;
        foreach (i; 0 .. items.length)
            total += headerHeight + heights_[i].at(f.time);
        kit.rounded(x0 - 1, y - 1, pageWidth + 2, total + 2, 19, rule);
        kit.rounded(x0, y, pageWidth, total, 18, rgb(0xfffdf9));
        foreach (i, ref it; items)
        {
            if (i)
                kit.fill(x0, y, pageWidth, 1, rule);
            headers_[i] = HitBox(x0, y, pageWidth, headerHeight);
            const hover = headers_[i].contains(f.pointerX, f.pointerY);
            if (hover)
            {
                kit.fill(x0, y + (i ? 1 : 0), pageWidth, headerHeight - (i ? 1 : 0), rgb(0x000000, 0.02));
                f.cursor = Affordance.activate;
            }
            kit.text(it.title, Style(Family.sans, 17, 600), x0 + 20, y + 35, ink);
            const meta = format!"Measurement: %s lines · %.0fpx"(metrics[i].lineCount, metrics[i].height);
            const metaRight = x0 + pageWidth - 48;
            kit.textRight(meta, Style(Family.mono, 12), metaRight, y + 34, muted);
            chevron(kit, x0 + pageWidth - 26, y + headerHeight / 2, turns_[i].at(f.time), hover ? accent : muted);
            y += headerHeight;
            const h = heights_[i].at(f.time);
            if (h > 0.5)
            {
                kit.clip(x0, y, pageWidth, h);
                kit.paragraph(prepared_[i], x0 + copyPadX, y, copyWidth, copyLineHeight, copy, ink);
                kit.clip(f.x, f.y, f.width, f.height);
            }
            y += h;
        }
        const contentBottom = y + scroll_ + 48;
        scroll_ = max(0.0, min(scroll_, contentBottom - (f.y + f.height)));
    }

    // A triangle pointing right, turned by `turn` quarter turns about (cx, cy).
    private static void chevron(Kit kit, double cx, double cy, double turn, vec4 c)
    {
        const a = turn * PI / 2, ca = cos(a), sa = sin(a);
        double[2][3] pts;
        static immutable double[2][3] shape = [[-3.5, -5], [3.5, 0], [-3.5, 5]];
        foreach (i, q; shape)
            pts[i] = [cx + q[0] * ca - q[1] * sa, cy + q[0] * sa + q[1] * ca];
        kit.polygon(pts[], c);
    }

    void event(ref Frame f, in Event e)
    {
        e.match!(
            (in PointerEvent p) {
                if (p.action != PointerAction.press)
                    return;
                foreach (i, h; headers_)
                    if (h.contains(p.pos.x, p.pos.y))
                        open_ = open_ == i ? size_t.max : i;
            },
            (in WheelEvent w) { scroll_ += w.exactY * 40; },
            (in _) {},
        );
    }
}
