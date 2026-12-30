/**
A Markdown document as the items a page is filled with: rows of set text with
their markers, tints and rules, top to bottom.
*/
module sparkles.paged.blocks;

import std.conv : text;

import sparkles.paged.fonts : Style;
import sparkles.paged.options;
import sparkles.paged.setting;
import sparkles.pdf : Color;
import sparkles.syntax.md.model;

/// Text at a place across the page.
struct Cell
{
    SetText set;
    float x = 0; /// from the text area's left edge
}

/// A vertical bar beside quoted text.
struct Bar
{
    float x = 0;
    Color color;
    /// Which quote it is: it runs on from the item above only in the same one.
    size_t quote;
}

/// A step down the page: lines that may be parted, or not.
struct Item
{
    /// Space over it, dropped at a page's top.
    float before = 0;
    /// Inside its tint, over its first line and under its last.
    float padTop = 0, padBottom = 0;
    float lineHeight = 0;
    uint lines = 1;
    /// See `policy.linesHere`. `orphans == lines` keeps it whole where a page
    /// can hold it.
    uint orphans = 1, widows = 1;
    /// It never ends a page: a heading, a table's head.
    bool keepWithNext;
    Cell[] cells;
    Bar[] bars;
    /// A tint behind it, from `left` to `right`.
    bool tinted;
    float left = 0, right = 0;
    /// A line under it (a table's row), or across its middle (a break).
    float ruleBelow = 0, ruleAcross = 0;
    /// The item shown again at the top of each page this one starts or
    /// continues on (a table's head), counted back from this one; 0 for none.
    size_t head;
    /// A heading, for the outline.
    string title;
    uint level; /// ditto

    float height() const @safe pure nothrow @nogc => padTop + lines * lineHeight + padBottom;
}

private enum ink = Color(26, 28, 31), quiet = Color(94, 101, 110), linkInk = Color(9, 82, 165),
    accentGreen = Color(26, 127, 55);

// Material Design icons, where Nerd Fonts keep them: those hue's preview shows.
private enum Icon : string
{
    checked = "\U000F0C52",
    unchecked = "\U000F0131",
    note = "\U000F02FD",
    tip = "\U000F0336",
    important = "\U000F017E",
    warning = "\U000F002A",
    caution = "\U000F0CE6",
}

/// Builds a document's items.
struct BlockBuilder
{
    private Setter* setter_;
    private PageOptions options_;
    private const(char)[] source_;
    private float width_ = 0;
    private PagedErrorKind failure_;
    private bool failed_;
    private size_t quotes_;

    Item[] items;
    ExportReport report;
    string title; /// the first heading's text

    @disable this(this);

    /// `width` is the text area's.
    this(Setter* setter, PageOptions options, float width)
    {
        setter_ = setter;
        options_ = options;
        width_ = width;
    }

    // Where blocks go: the left edge, the bars beside them, and whether they
    // sit close (in a list).
    private static struct Place
    {
        float left = 0;
        Bar[] bars;
        bool close;
        uint depth; // of lists
        Color color = ink;
    }

    private float unit() const => options_.textSize;
    private float bodyLine() const => unit * 1.45f;

    /// Adds every block of `doc`.
    PagedResult!bool build(in MdDoc doc)
    {
        source_ = doc.source;
        blocks(doc.root.children, Place.init);
        return failed_ ? pagedErr!bool(failure_) : pagedOk(true);
    }

    private void blocks(in MdBlock[] list, Place at)
    {
        foreach (ref const b; list)
            block(b, at);
    }

    private void block(in MdBlock b, Place at)
    {
        final switch (b.kind)
        {
        case MdBlockKind.document:
        case MdBlockKind.codeGroup: // every tab shows, each under its label
        case MdBlockKind.tryBlock:
            blocks(b.children, at);
            break;
        case MdBlockKind.heading:
            heading(b, at);
            break;
        case MdBlockKind.paragraph:
            paragraph(b.inlines, at, 0);
            break;
        case MdBlockKind.codeFence:
            code(b, at);
            break;
        case MdBlockKind.blockQuote:
            quote(b, at);
            break;
        case MdBlockKind.list:
            listOf(b, at);
            break;
        case MdBlockKind.listItem: // only within a list
        case MdBlockKind.tableRow: // only within a table
        case MdBlockKind.tableCell:
            break;
        case MdBlockKind.thematicBreak:
            Item rule = {before: unit, lineHeight: unit, left: at.left, right: width_, ruleAcross: 0.6f, bars: at.bars};
            items ~= rule;
            break;
        case MdBlockKind.table:
            table(b, at);
            break;
        case MdBlockKind.htmlBlock:
            ++report.htmlBlocks;
            break;
        }
    }

    private void heading(in MdBlock b, Place at)
    {
        static immutable float[6] scale = [2.0f, 1.55f, 1.28f, 1.1f, 1, 0.95f];
        const level = b.level < 1 ? 1 : b.level > 6 ? 6 : b.level;
        const size = unit * scale[level - 1];
        auto runs = flatten(b.inlines, Style.bold, size, ink);
        auto t = set(runs, size * 1.25f, width_ - at.left, Align.start);
        if (t is null)
            return;
        Item item = {before: size * (level == 1 ? 1.1f : 1.25f), keepWithNext: true, title: plain(runs), level: level};
        place(item, t, at);
        item.orphans = item.lines; // a heading is not parted
        if (!title.length)
            title = item.title;
        items ~= item;
    }

    // Adds a paragraph; true when it added anything.
    private bool paragraph(in MdInline[] inlines, Place at, size_t cutoff)
    {
        auto runs = flatten(inlines, 0, unit, at.color, cutoff);
        if (!plain(runs).length)
            return false;
        auto t = set(runs, bodyLine, width_ - at.left, options_.justify ? Align.justify : Align.start);
        if (t is null)
            return false;
        Item item = {before: unit * (at.close ? 0.3f : 0.75f), orphans: options_.orphans, widows: options_.widows};
        place(item, t, at);
        items ~= item;
        return true;
    }

    private void listOf(in MdBlock list, Place at)
    {
        Place inner = at;
        inner.left += unit * 2;
        inner.depth = at.depth + 1;
        size_t number;
        foreach (i, ref const entry; list.children)
        {
            if (list.ordered)
                number = i ? number + 1 : firstNumber(entry);
            const from = items.length;
            inner.close = i != 0 || at.depth != 0; // the list's first entry stands off like a paragraph
            foreach (k, ref const c; entry.children)
            {
                block(c, inner);
                inner.close = true;
            }
            if (items.length == from) // an empty entry still shows its marker
            {
                Item empty = {before: unit * 0.3f, lineHeight: bodyLine, bars: inner.bars};
                items ~= empty;
            }
            const task = entry.checkbox >= 0;
            const marker = entry.checkbox == 1 ? "[x]" : task ? "[ ]"
                : list.ordered ? text(number, ".") : at.depth % 2 ? "–" : "•";
            auto t = set([task && setter_.faces.icons ? icon(entry.checkbox == 1 ? Icon.checked : Icon.unchecked,
                entry.checkbox == 1 ? accentGreen : quiet, marker) : Run(marker, 0, unit, quiet)],
                bodyLine, unit * 4, Align.end);
            if (t !is null) // right-aligned, a little left of the text
                items[from].cells = Cell(t, inner.left - unit * 4.55f) ~ items[from].cells; // it reads first
        }
    }

    // The number an ordered list starts with, from its first marker.
    private size_t firstNumber(in MdBlock entry) const
    {
        size_t n, digits;
        foreach (char c; source_[entry.span.start .. entry.span.end])
        {
            if (c < '0' || c > '9' || digits == 9) // CommonMark allows nine
                break;
            n = n * 10 + (c - '0');
            ++digits;
        }
        return digits ? n : 1;
    }

    private void quote(in MdBlock b, Place at)
    {
        import sparkles.syntax.md.render_html : calloutMarker;

        Place inner = at;
        inner.left += unit * 1.4f;
        inner.close = false;
        string type, name;
        const cutoff = calloutMarker(source_, b, type, name);
        Color accent = Color(205, 210, 216);
        Icon mark = Icon.note;
        if (!cutoff)
            inner.color = quiet;
        else
            switch (type)
            {
            case "tip": accent = accentGreen; mark = Icon.tip; break;
            case "important": accent = Color(130, 80, 223); mark = Icon.important; break;
            case "warning": accent = Color(154, 103, 0); mark = Icon.warning; break;
            case "caution": accent = Color(207, 34, 46); mark = Icon.caution; break;
            default: accent = Color(9, 105, 218);
            }
        inner.bars = at.bars ~ Bar(at.left + unit * 0.3f, accent, ++quotes_);
        if (cutoff)
        {
            auto t = set([Run(name, Style.bold, unit, accent)], bodyLine, width_ - inner.left, Align.start);
            if (t !is null)
            {
                Item item = {before: unit * 0.75f, keepWithNext: true};
                place(item, t, inner);
                if (setter_.faces.icons)
                    if (auto sign = set([icon(mark, accent)], bodyLine, unit * 2, Align.start))
                    {
                        item.cells[0].x += unit * 1.4f;
                        item.cells ~= Cell(sign, inner.left);
                    }
                items ~= item;
                inner.close = true;
            }
        }
        bool first = true;
        foreach (ref const c; b.children)
        {
            if (cutoff && first && c.kind == MdBlockKind.paragraph)
            {
                first = false;
                cast(void) paragraph(c.inlines, inner, cutoff);
            }
            else
                block(c, inner);
            inner.close = cutoff != 0;
        }
    }

    private void code(in MdBlock b, Place at)
    {
        import std.algorithm.searching : countUntil;

        const pad = unit * 0.7f, size = unit * 0.84f, line = size * 1.4f;
        const left = at.left, inside = width_ - left - 2 * pad;
        auto fence = fenceBody(b, source_);
        string body_ = visible(fence.text);
        const indented = b.codeBody.start == b.span.start; // a fence's body starts a line later
        while (body_.length && (body_[$ - 1] == '\n' || body_[$ - 1] == '\r'))
            body_ = body_[0 .. $ - 1];
        if (b.label.length)
        {
            auto t = set([Run(b.label.idup, 0, size, quiet)], line, inside, Align.start);
            if (t !is null)
            {
                Item item = {before: unit * 0.75f, keepWithNext: true};
                place(item, t, at);
                items ~= item;
            }
        }
        const(CodeSpan)[] spans = options_.highlight is null ? null : options_.highlight(b.infoLang, body_);
        const from = items.length;
        size_t start;
        while (start <= body_.length)
        {
            const n = body_[start .. $].countUntil('\n');
            const end = n < 0 ? body_.length : start + n;
            size_t stop = end;
            if (stop > start && body_[stop - 1] == '\r')
                --stop;
            // An indented block's own indentation, up to its four columns.
            size_t first = start;
            if (indented)
                while (first < stop && first - start < 4 && body_[first] == ' ')
                    ++first;
            if (indented && first == start && first < stop && body_[first] == '\t')
                ++first;
            // The line's text between the spans' edges.
            Run[] runs;
            void add(size_t a, size_t z, Color color)
            {
                if (a < z)
                    runs ~= Run(body_[a .. z], Style.mono, size, color);
            }
            size_t pen = first;
            while (spans.length && spans[0].end <= start)
                spans = spans[1 .. $];
            foreach (s; spans)
            {
                if (s.start >= stop)
                    break;
                const a = s.start > pen ? s.start : pen, z = s.end < stop ? s.end : stop;
                add(pen, a, ink);
                add(a, z, s.color);
                pen = z > pen ? z : pen;
            }
            add(pen, stop, ink);
            auto t = set(runs, line, inside, Align.start, true);
            if (t is null)
                return;
            Item item = {tinted: true, left: left, right: width_};
            place(item, t, at);
            item.cells[0].x += pad;
            items ~= item;
            start = end + 1;
        }
        items[from].before = b.label.length ? unit * 0.2f : unit * 0.75f;
        items[from].padTop = pad;
        items[$ - 1].padBottom = pad;
        // Two lines at least on either side of a page's edge.
        if (items.length - from > 1)
            items[from].keepWithNext = items[$ - 2].keepWithNext = true;
    }

    private void table(in MdBlock b, Place at)
    {
        import std.algorithm.comparison : max, min;

        const size = unit * 0.92f, line = size * 1.4f;
        const columns = b.children.length ? b.children[0].children.length : 0;
        if (!columns)
            return;
        auto natural = new float[](columns), least = new float[](columns);
        natural[] = least[] = 0;
        SetText[][] rows;
        foreach (r, ref const row; b.children)
        {
            auto set = new SetText[](columns);
            foreach (c, ref const cell; row.children)
            {
                if (c >= columns)
                    break;
                auto t = SetText.prepare(*setter_, flatten(cell.inlines, r ? 0 : Style.bold, size, at.color), line);
                if (t.hasError)
                    return fail(t.error.kind);
                set[c] = t.value;
                natural[c] = max(natural[c], set[c].natural + 0.01f); // over what rounding takes
                least[c] = max(least[c], set[c].narrowest + 0.01f);
            }
            rows ~= set;
        }
        // Many columns leave little: the gaps take half of it at most.
        const room = width_ - at.left > 0 ? width_ - at.left : 0;
        const gap = min(unit, room / (2 * columns));
        const widths = columnWidths(natural, least, room - gap * (columns - 1));
        const first = items.length;
        foreach (r, set; rows)
        {
            Item item = {before: r ? 0 : unit * 0.75f, padTop: unit * 0.3f, padBottom: unit * 0.3f, lineHeight: line,
                left: at.left, right: at.left, ruleBelow: r ? 0.4f : 0.9f, bars: at.bars, keepWithNext: r == 0 && rows.length > 1,
                head: r};
            float x = at.left;
            foreach (c, t; set)
            {
                if (t !is null)
                {
                    const how = c < b.aligns.length ? b.aligns[c] : ColAlign.none;
                    t.fill(*setter_, widths[c], how == ColAlign.right ? Align.end
                        : how == ColAlign.center ? Align.center : Align.start);
                    item.cells ~= Cell(t, x);
                    item.lines = max(item.lines, t.lineCount);
                }
                x += widths[c] + gap;
            }
            item.right = x - gap;
            item.orphans = item.lines; // whole, where a page can hold it
            items ~= item;
        }
        assert(items.length == first + rows.length);
    }

    // An icon as tall as a line's capitals and a little more, for the cell
    // of a Nerd Font is narrower than its icons were drawn.
    private Run icon(Icon which, Color color, string said = null) const
    {
        Run r = {text: which, style: Style.icon, size: unit * 1.5f, color: color, said: said};
        return r;
    }

    // `set`'s paragraph, as the item's first cell and height.
    private static void place(ref Item item, SetText t, Place at)
    {
        item.lineHeight = t.lineHeight;
        item.lines = t.lineCount;
        item.cells ~= Cell(t, at.left);
        item.bars = at.bars;
    }

    private SetText set(Run[] runs, float line, float width, Align alignment, bool verbatim = false)
    {
        auto t = SetText.prepare(*setter_, runs, line, verbatim);
        if (t.hasError)
        {
            fail(t.error.kind);
            return null;
        }
        t.value.fill(*setter_, width, alignment);
        return t.value;
    }

    private void fail(PagedErrorKind kind)
    {
        failure_ = failed_ ? failure_ : kind;
        failed_ = true;
    }

    // Inline markup as styled runs, from byte `cutoff` on.
    private Run[] flatten(in MdInline[] inlines, uint style, float size, Color color, size_t cutoff = 0)
    {
        Run[] runs;
        void walk(in MdInline[] list, Run how)
        {
            foreach (ref const i; list)
            {
                if (i.span.end <= cutoff && i.span.end > i.span.start)
                    continue;
                auto r = how;
                const from = i.span.start < cutoff ? cutoff : i.span.start;
                r.text = i.span.end <= source_.length && from <= i.span.end ? source_[from .. i.span.end] : null;
                final switch (i.kind)
                {
                case MdInlineKind.text:
                    r.text = visible(r.text);
                    runs ~= r;
                    break;
                case MdInlineKind.reference:
                    r.text = i.text;
                    runs ~= r;
                    break;
                case MdInlineKind.codeSpan:
                    r.style = Style.mono;
                    r.size *= 0.9f;
                    r.shaded = true;
                    r.text = visible(r.text);
                    runs ~= r;
                    break;
                case MdInlineKind.lineBreak:
                    if (runs.length) // (not right after a callout's marker)
                    {
                        r.text = "\u2028";
                        r.shaded = false;
                        runs ~= r;
                    }
                    break;
                case MdInlineKind.emphasis:
                    r.style |= Style.italic;
                    walk(i.children, r);
                    break;
                case MdInlineKind.strong:
                    r.style |= Style.bold;
                    walk(i.children, r);
                    break;
                case MdInlineKind.strikethrough:
                    r.strike = true;
                    walk(i.children, r);
                    break;
                case MdInlineKind.link:
                    r.link = absolute(i.linkDest);
                    if (r.link.length)
                        r.color = linkInk;
                    walk(i.children, r);
                    break;
                case MdInlineKind.image:
                    ++report.images;
                    r.style |= Style.italic;
                    r.color = quiet;
                    r.text = "[image";
                    runs ~= r;
                    if (i.children.length)
                    {
                        r.text = ": ";
                        runs ~= r;
                        walk(i.children, r);
                    }
                    r.text = "]";
                    runs ~= r;
                    break;
                }
            }
        }
        Run how = {style: style, size: size, color: color};
        walk(inlines, how);
        return runs;
    }

    private static string plain(in Run[] runs)
    {
        import std.string : strip;

        string s;
        foreach (ref const r; runs)
            s ~= r.text == "\u2028" ? " " : r.text;
        // As it is set: a line's end in the source is a space.
        string joined;
        foreach (char c; s)
            if (c != ' ' && c != '\n' && c != '\t' && c != '\r')
                joined ~= c;
            else if (joined.length && joined[$ - 1] != ' ')
                joined ~= ' ';
        return joined.strip;
    }
}

// Text without terminal escapes or the controls a font has no picture of.
private string visible(scope const(char)[] s) @safe pure
{
    import std.algorithm.searching : canFind;
    import sparkles.base.text.ansi : byAnsiToken;

    if (!s.canFind!(c => c < ' ' && c != '\n' && c != '\t' && c != '\r' || c == 0x7F))
        return s.idup;
    string r;
    foreach (t; s.byAnsiToken)
        if (!t.isEscape)
            foreach (char c; t.slice)
                if (c >= ' ' && c != 0x7F || c == '\n' || c == '\t' || c == '\r')
                    r ~= c;
    return r;
}

@("paged.blocks.visible")
@safe pure unittest
{
    assert(visible("plain\ttext\n") == "plain\ttext\n");
    assert(visible("\x1b[1;31mred\x1b[0m\x07 é") == "red é");
}

// `uri` where it leads somewhere from a file of its own: with a scheme of the web
// or mail. A path or anchor means something only where the source was.
private string absolute(scope const(char)[] uri) @safe pure
{
    import std.algorithm.searching : startsWith;
    import std.ascii : toLower;

    return uri.startsWith!((a, b) => a.toLower == b)("https://", "http://", "mailto:") ? uri.idup : null;
}

/**
Widths for a table's columns within `room`: their natural ones if those fit;
else each at least what its longest word needs, the rest shared by what each
still wants; and where not even the words fit, in proportion to them.
*/
package float[] columnWidths(scope const(float)[] natural, scope const(float)[] least, float room) @safe pure nothrow
{
    import std.algorithm.iteration : sum;

    const wanted = natural.sum(0.0f), needed = least.sum(0.0f);
    auto w = natural.dup;
    if (wanted <= room)
        return w;
    if (needed >= room)
        foreach (i, ref v; w)
            v = needed > 0 ? least[i] * room / needed : 0;
    else
        foreach (i, ref v; w)
            v = least[i] + (natural[i] - least[i]) * (room - needed) / (wanted - needed);
    return w;
}

@("paged.blocks.columnWidths")
@safe pure nothrow unittest
{
    assert(columnWidths([10, 20], [5, 5], 40) == [10f, 20]);
    assert(columnWidths([10, 50], [10, 10], 40) == [10f, 30]);
    assert(columnWidths([100, 100], [30, 10], 20) == [15f, 5]);
}
