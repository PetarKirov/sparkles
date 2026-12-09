/**
The demo app: a tab bar of pages, each a pretext demo redone on
`sparkles:text-layout`, painted in pixels on the Vulkan canvas.

Keys: `1`–`9`, `0` pick a page, `[`/`]` step through them, `h` toggles the
timing readout: the frame's CPU time, then the page's own layout time.
*/
module shell;

import core.time : MonoTime;
import std.algorithm : max, min;
import std.format : format;

import sparkles.base.term_control : PointerShape;
import sparkles.input : Event, isEndOfInput, KeyAction, KeyEvent, match, PointerAction, PointerEvent;
import sparkles.ui.layout : Frame_ = Frame;
import sparkles.ui.widget : Builder, WidgetKind, WidgetTree;

import kit;

/// The pages, in tab order.
Page[] allPages()
{
    import pages.accordion : Accordion;
    import pages.ascii : Ascii;
    import pages.bubbles : Bubbles;
    import pages.dynamic_layout : DynamicLayout;
    import pages.editorial : Editorial;
    import pages.ellipsis : Ellipsis;
    import pages.justification : Justification;
    import pages.markdown_chat : MarkdownChat;
    import pages.masonry : Masonry;
    import pages.rich_note : RichNote;

    return [
        cast(Page) new Accordion,
        new Bubbles,
        new DynamicLayout,
        new Ascii,
        new Editorial,
        new Justification,
        new RichNote,
        new MarkdownChat,
        new Ellipsis,
        new Masonry,
    ];
}

private struct Size2
{
    double width, height;
}

/// The application component `runApp` drives.
final class Demos
{
    Kit kit;
    Page[] pages;
    size_t current;
    bool hud = true;
    /// `--shot`: capture after `shotFrames` frames, then quit.
    string shotPath;
    int shotFrames = 30;

    private MonoTime start_, last_;
    private bool started_;
    private Frame frame_;
    private double frameMicros_ = 0, layoutMicros_ = 0;
    private PointerKind cursor_;
    private enum tabHeight = 44;
    private HitBox[] tabs_;
    private int painted_;

    ///
    this(string fontDir)
    {
        kit = new Kit(fontDir);
        pages = allPages();
    }

    /// Selects the page named `name` (case-insensitive prefix); false if none.
    bool select(string name)
    {
        import std.uni : toLower;
        import std.algorithm : startsWith;
        foreach (i, p; pages)
            if (p.name.toLower.startsWith(name.toLower))
            {
                current = i;
                return true;
            }
        return false;
    }

    /// No widgets: everything is painted.
    WidgetTree view(H)(ref H h)
    {
        auto b = Builder();
        return b.finish(b.container(WidgetKind.column, (uint[]).init));
    }

    /// One frame: the page, then the tab bar over it.
    void paint(H)(ref H h, in WidgetTree, in Frame_[])
    {
        const now = MonoTime.currTime;
        if (!started_)
        {
            start_ = last_ = now;
            started_ = true;
        }
        const t0 = now;
        kit.canvas = h.canvas();
        kit.scale = h.fontDensity > 0 ? h.fontDensity : 1;
        h.images(&kit.images);
        const device = h.pixels;
        const size = Size2(device.width / kit.scale, device.height / kit.scale);
        frame_.kit = kit;
        frame_.x = 0;
        frame_.y = tabHeight;
        frame_.width = size.width;
        // A window shorter than the tab bar leaves the page no room, not less.
        frame_.height = max(0.0, size.height - tabHeight);
        frame_.time = (now - start_).total!"usecs" / 1e6;
        frame_.dt = min((now - last_).total!"usecs" / 1e6, 0.05);
        last_ = now;
        frame_.animating = false;
        frame_.cursor = PointerKind.arrow;
        frame_.layoutMicros = 0;

        kit.clip(0, tabHeight, size.width, frame_.height);
        pages[current].paint(frame_);
        kit.canvas.unclipPx();
        drawTabs(size.width);

        frameMicros_ = frameMicros_ * 0.9 + 0.1 * (MonoTime.currTime - t0).total!"usecs";
        layoutMicros_ = layoutMicros_ * 0.9 + 0.1 * frame_.layoutMicros;
        if (frame_.cursor != cursor_)
        {
            cursor_ = frame_.cursor;
            h.pointerShape(cursor_ == PointerKind.hand ? PointerShape.pointer
                : cursor_ == PointerKind.grab ? PointerShape.grab
                : cursor_ == PointerKind.grabbing ? PointerShape.grabbing : PointerShape.default_);
        }
        ++painted_;
        if (shotPath.length)
        {
            if (painted_ == shotFrames)
                h.screenshot(shotPath);
            if (painted_ > shotFrames + 10)
                return h.quit();
        }
    }

    private void drawTabs(double width)
    {
        kit.fill(0, 0, width, tabHeight, rgb(0x14110f));
        kit.fill(0, tabHeight - 1, width, 1, rgb(0x2d2925));
        const hudStyle = Style(Family.mono, 12);
        const hudText = hud ? format!"frame %.2f ms · %.1f µs"(frameMicros_ / 1000, layoutMicros_) : "";
        // The tabs take what the readout leaves; past that, their type and
        // padding shrink together (down to 11 px) so every page stays reachable.
        double room = width - 28 - (hud ? kit.width(hudText, hudStyle) + 24 : 0);
        // The row as it will be drawn, at scale `f`.
        double rowWidth(double f)
        {
            double w = 0;
            foreach (p; pages)
                w += kit.width(p.name, Style(Family.serif, 15 * f, 500)) + 24 * f;
            return w;
        }
        double fit = 1;
        foreach (_; 0 .. 3) // widths are not quite linear in size (rounding): settle
        {
            const w = rowWidth(fit);
            if (w <= room)
                break;
            fit = max(11.0 / 15, fit * room / w);
        }
        // Too narrow for the tabs and the readout at the smallest type: the
        // pages stay reachable and the readout yields.
        bool showHud = hud;
        if (hud && rowWidth(fit) > room)
        {
            showHud = false;
            room = width - 28;
            fit = 1;
            foreach (_; 0 .. 3)
            {
                const w = rowWidth(fit);
                if (w <= room)
                    break;
                fit = max(11.0 / 15, fit * room / w);
            }
        }
        // Narrower still: the current page between ‹ and ›, which step through
        // the pages (the hit boxes of the previous and next tabs).
        if (rowWidth(fit) > room + 1)
        {
            const cst = Style(Family.serif, 15, 500);
            tabs_.length = pages.length;
            tabs_[] = HitBox.init;
            const prev = (current + pages.length - 1) % pages.length, next = (current + 1) % pages.length;
            tabs_[prev] = HitBox(0, 0, 48, tabHeight);
            tabs_[next] = HitBox(width - 48, 0, 48, tabHeight);
            kit.textCentred("‹", Style(Family.serif, 22, 500), 24, kit.baselineIn(0, tabHeight, Style(Family.serif, 22, 500)),
                rgb(0xa39a8f));
            kit.textCentred("›", Style(Family.serif, 22, 500), width - 24,
                kit.baselineIn(0, tabHeight, Style(Family.serif, 22, 500)), rgb(0xa39a8f));
            const label = format!"%s  %s/%s"(pages[current].name, current + 1, pages.length);
            kit.textCentred(label, cst, width / 2, kit.baselineIn(6, tabHeight - 12, cst), rgb(0xd99c6b));
            return;
        }
        const st = Style(Family.serif, 15 * fit, 500);
        const pad = 10 * fit;
        double x = 14;
        tabs_.length = pages.length;
        foreach (i, p; pages)
        {
            const w = kit.width(p.name, st) + 2 * pad;
            tabs_[i] = HitBox(x, 6, w, tabHeight - 12);
            if (i == current)
                kit.rounded(x, 7, w, tabHeight - 14, 6, rgb(0x2a2520));
            kit.text(p.name, st, x + pad, kit.baselineIn(6, tabHeight - 12, st),
                i == current ? rgb(0xd99c6b) : rgb(0xa39a8f));
            x += w + 4 * fit;
        }
        if (showHud)
            kit.textRight(hudText, hudStyle, width - 14, 27, rgb(0x6c645b));
    }

    /// Routes keys to the shell, the rest to the page.
    void handle(H)(ref H h, in Event e)
    {
        if (isEndOfInput(e))
            return h.quit();
        bool mine;
        e.match!(
            (in KeyEvent k) {
                if (k.action == KeyAction.release)
                    return;
                if (k.ch >= '1' && k.ch <= '9' && k.ch - '1' < pages.length)
                {
                    current = k.ch - '1';
                    mine = true;
                }
                else if (k.ch == '0' && pages.length >= 10)
                {
                    current = 9;
                    mine = true;
                }
                else if (k.ch == ']' || k.ch == '[')
                {
                    current = (current + (k.ch == ']' ? 1 : pages.length - 1)) % pages.length;
                    mine = true;
                }
                else if (k.ch == 'h')
                {
                    hud = !hud;
                    mine = true;
                }
                else if (k.ch == 'q')
                {
                    h.quit();
                    mine = true;
                }
            },
            (in PointerEvent device) {
                const p = scaled(device, kit.scale);
                if (p.action == PointerAction.press && p.pos.y < tabHeight)
                {
                    foreach (i, t; tabs_)
                        if (t.contains(p.pos.x, p.pos.y))
                            current = i;
                    mine = true;
                }
                frame_.pointerX = p.action == PointerAction.leave ? double.nan : p.pos.x;
                frame_.pointerY = p.action == PointerAction.leave ? double.nan : p.pos.y;
            },
            (in _) {},
        );
        if (!mine)
            pages[current].event(frame_, inCss(e, kit.scale));
    }
}

// Pointer positions in CSS pixels.
private PointerEvent scaled(in PointerEvent p, double scale)
{
    PointerEvent q = p;
    q.pos.x = cast(int) (p.pos.x / scale);
    q.pos.y = cast(int) (p.pos.y / scale);
    return q;
}

private Event inCss(in Event e, double scale)
{
    import sparkles.input : WheelEvent;
    Event out_ = e;
    e.match!(
        (in PointerEvent p) { out_ = Event(scaled(p, scale)); },
        (in WheelEvent w) {
            WheelEvent q = w;
            q.pos.x = cast(int) (w.pos.x / scale);
            q.pos.y = cast(int) (w.pos.y / scale);
            out_ = Event(q);
        },
        (in _) {},
    );
    return out_;
}
