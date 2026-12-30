/**
The export itself: a document's items put on pages, and the pages written.

Items go down a page until one does not fit. A paragraph is then parted where
`policy.linesHere` allows, a heading moves on with what it heads, and a table's
row stays whole, its head repeated on the next page. All of it is decided
before anything is drawn, so a page number can say how many there are.
*/
module sparkles.paged.exporter;

import std.algorithm.searching : canFind;

import sparkles.paged.blocks : Bar, BlockBuilder, Item;
import sparkles.paged.options;
import sparkles.paged.policy : leastLines, linesHere;
import sparkles.paged.setting;
import sparkles.pdf : Color, Document, DocumentOptions;
import sparkles.syntax.md.model : MdDoc;
import sparkles.text_layout : TextEngine;

/// A document written.
struct Exported
{
    /// The PDF file.
    const(ubyte)[] file;
    /// What was left out of it.
    ExportReport report;
}

/**
Sets `doc` in `fonts` and writes it as PDF. The same input gives the same
bytes. Fails when a named font cannot be read or embedded, or the page leaves
no room; what the format cannot show is left out and counted in the report.
*/
PagedResult!Exported exportPdf(in MdDoc doc, in PageFonts fonts, PageOptions options = PageOptions.init) @system
{
    const width = options.width - 2 * options.margin, numberLine = options.textSize * 0.85f * 1.4f;
    // A page's number stands in the margin under the text, or over the edge of
    // a margin too narrow for it.
    const inMargin = options.height - options.margin * 0.6f, onPage = options.height - numberLine;
    const numberTop = inMargin < onPage ? inMargin : onPage;
    const under = options.pageNumbers && numberTop < options.height - options.margin ? numberTop
        : options.height - options.margin;
    const height = under - options.margin;
    // A line of text and a few words across, on a page the format allows.
    if (!(options.margin >= 0 && options.textSize >= 1 && options.textSize <= 200 && width >= options.textSize * 8
            && height >= options.textSize * 6 && options.width <= 14_400 && options.height <= 14_400))
        return pagedErr!Exported(PagedErrorKind.invalidPage);

    Setter setter;
    setter.engine = new TextEngine;
    auto pages = Document(DocumentOptions(options.title, null, options.language));
    ExportReport report;
    const opened = setter.faces.open(*setter.engine, pages, fonts, report);
    if (opened.hasError)
        return pagedErr!Exported(opened.error.kind, opened.error.font);

    auto builder = BlockBuilder(&setter, options, width);
    const built = builder.build(doc);
    if (built.hasError)
        return pagedErr!Exported(built.error.kind);
    if (!options.title.length)
        pages.title = builder.title;

    const placed = paginate(builder.items, height);
    const count = placed.length ? placed[$ - 1].page + 1 : 1;
    size_t next;
    foreach (page; 0 .. count)
    {
        cast(void) pages.addPage(options.width, options.height).value;
        for (; next < placed.length && placed[next].page == page; ++next)
            draw(pages, setter, builder.items[placed[next].item], placed[next], options.margin,
                next && placed[next - 1].page == page ? builder.items[placed[next - 1].item].bars : null);
        if (!options.pageNumbers)
            continue;
        import std.conv : text;

        const size = options.textSize * 0.85f;
        auto number = SetText.prepare(setter, [Run(text(page + 1, " / ", count), 0, size, Color(94, 101, 110))], numberLine);
        if (number.hasError)
            return pagedErr!Exported(number.error.kind);
        number.value.fill(setter, width, Align.center);
        number.value.draw(pages, setter, 0, 1, options.margin, numberTop);
    }
    report.pages = count;
    report.boxed = pages.boxedClusters;
    report.images = builder.report.images;
    report.htmlBlocks = builder.report.htmlBlocks;
    return pagedOk(Exported(pages.finish, report));
}

/// Lines of an item on a page.
package struct Placed
{
    size_t item;
    size_t page;
    uint from, count;
    /// Where they start, down from the text area's top: the first line, or
    /// the padding over it.
    float y = 0;
    /// The space over them on the page, which a quote's bar runs through.
    float gap = 0;
}

/// Puts `items` on pages whose text area is `height` tall.
package Placed[] paginate(in Item[] items, float height) @safe pure
{
    enum slack = 0.01f; // what adding many heights may gather
    Placed[] placed;
    size_t page;
    float y = 0;
    bool top = true;

    void turn()
    {
        ++page;
        y = 0;
        top = true;
    }
    // The heights `i` cannot be parted from: its own least, or, kept with what
    // follows, all of it and that one's.
    float together(size_t i, bool top)
    {
        float h = top ? 0 : items[i].before;
        for (; items[i].keepWithNext && i + 1 < items.length; ++i)
            h += items[i].height + items[i + 1].before;
        const least = leastLines(items[i].lines, items[i].orphans, items[i].widows);
        return h + items[i].padTop + least * items[i].lineHeight + (least == items[i].lines ? items[i].padBottom : 0);
    }
    // At a page's top, item `i`'s table head again.
    void repeatHead(size_t i)
    {
        const back = items[i].head;
        if (!top || !back)
            return;
        const h = &items[i - back];
        if (h.height + items[i].padTop + items[i].lineHeight > height)
            return; // no room for both: the row matters more
        placed ~= Placed(i - back, page, 0, h.lines, y);
        y += h.height;
        top = false;
    }

    foreach (i, ref const item; items)
    {
        // A chain taller than a page starts where it is, like anything else.
        if (!top && y + together(i, top) > height + slack && together(i, top: true) <= height + slack)
            turn();
        if (top && !item.title.length)
            repeatHead(i);
        uint from;
        while (from < item.lines)
        {
            const gap = top || from || item.head ? 0 : item.before;
            const start = y + gap;
            const pad = from ? 0 : item.padTop;
            const free = height + slack - start - pad;
            auto room = free > 0 ? cast(uint) (free / item.lineHeight) : 0;
            const left = item.lines - from;
            // The last line needs the padding under it too.
            if (room >= left && left * item.lineHeight + item.padBottom > free)
                room = left - 1;
            auto n = linesHere(left, room, from ? 1 : item.orphans, item.widows);
            if (!n)
            {
                if (!top && !(placed.length && placed[$ - 1].page == page && onlyHead(items, placed, page, i)))
                {
                    turn();
                    repeatHead(i);
                    continue;
                }
                // A page of its own does not hold it: part it anywhere.
                n = room ? (room < left ? room : left) : 1;
            }
            placed ~= Placed(i, page, from, n, start, gap);
            y = start + pad + n * item.lineHeight;
            from += n;
            top = false;
            if (from == item.lines)
                y += item.padBottom;
            else
            {
                turn();
                repeatHead(i);
            }
        }
    }
    return placed;
}

// Whether page `page` holds nothing yet but item `i`'s repeated head.
private bool onlyHead(in Item[] items, in Placed[] placed, size_t page, size_t i) @safe pure nothrow @nogc
{
    const back = items[i].head;
    return back && placed[$ - 1].item == i - back && (placed.length < 2 || placed[$ - 2].page != page);
}

private void draw(ref Document pages, ref Setter setter, ref Item item, in Placed at, float margin, in Bar[] above) @system
{
    const first = at.from == 0, last = at.from + at.count == item.lines;
    const top = margin + at.y;
    const lines = top + (first ? item.padTop : 0);
    const bottom = lines + at.count * item.lineHeight + (last ? item.padBottom : 0);
    if (item.tinted)
        cast(void) pages.rectangle(margin + item.left, top, item.right - item.left, bottom - top, codeTint);
    foreach (b; item.bars)
    {
        const gap = above.canFind(b) ? at.gap : 0;
        cast(void) pages.rectangle(margin + b.x, top - gap, 2, bottom - top + gap, b.color);
    }
    const rule = Color(190, 196, 203);
    if (item.ruleAcross > 0)
        cast(void) pages.rectangle(margin + item.left, (top + bottom) / 2, item.right - item.left, item.ruleAcross, rule);
    if (item.ruleBelow > 0 && last)
        cast(void) pages.rectangle(margin + item.left, bottom - item.ruleBelow, item.right - item.left, item.ruleBelow, rule);
    if (item.title.length && first)
        cast(void) pages.heading(item.title, item.level, top - margin * 0.1f);
    foreach (c; item.cells)
        if (c.set !is null)
            c.set.draw(pages, setter, at.from, at.count, margin + c.x, lines);
}

version (unittest)
{
    private Item textItem(uint lines, uint orphans = 2, uint widows = 2) @safe pure
    {
        Item i = {lineHeight: 10, lines: lines, orphans: orphans, widows: widows};
        return i;
    }
}

@("paged.exporter.paginate.widowsAndOrphans")
@safe pure unittest
{
    // Ten lines a page: eight, then five of which two may stay.
    const p = paginate([textItem(8), textItem(5)], 100);
    assert(p == [Placed(0, 0, 0, 8, 0), Placed(1, 0, 0, 2, 80), Placed(1, 1, 2, 3, 0)]);
    // Nine, and a paragraph no page edge may part so: it moves whole.
    assert(paginate([textItem(9), textItem(5)], 100)[1] == Placed(1, 1, 0, 5, 0));
    // One line would be left over: two go.
    assert(paginate([textItem(6), textItem(5)], 100)[1 .. $] == [Placed(1, 0, 0, 3, 60), Placed(1, 1, 3, 2, 0)]);
}

@("paged.exporter.paginate.keepWithNext")
@safe pure unittest
{
    Item heading = {lineHeight: 10, keepWithNext: true, before: 5};
    // The heading fits, but not with two lines under it.
    assert(paginate([textItem(8), heading, textItem(4)], 100)[1 .. $]
        == [Placed(1, 1, 0, 1, 0), Placed(2, 1, 0, 4, 10)]);
    // Its space, which a fresh page drops, does not make the two too tall for one.
    Item title = {lineHeight: 20, keepWithNext: true, before: 25};
    assert(paginate([textItem(1), title, textItem(3, 3)], 60)[1 .. $] == [Placed(1, 1, 0, 1, 0), Placed(2, 1, 0, 3, 20)]);
    // At a page's top nothing stands over it, elsewhere its space does.
    assert(paginate([textItem(2), heading, textItem(4)], 100)[1] == Placed(1, 0, 0, 1, 25, 5));
}

@("paged.exporter.paginate.tables")
@safe pure unittest
{
    Item[] table;
    foreach (r; 0 .. 6)
    {
        auto row = textItem(3, 3, 1);
        row.head = r;
        row.keepWithNext = r == 0;
        row.lines = row.orphans = r ? 3 : 1;
        table ~= row;
    }
    // Three rows under the head, then the head again and the last two.
    const p = paginate(table, 100);
    assert(p.length == 7 && p[4] == Placed(0, 1, 0, 1, 0) && p[5] == Placed(4, 1, 0, 3, 10));
    // A row taller than a page is parted, under the head each time.
    auto tall = table[0 .. 2].dup;
    tall[1].lines = tall[1].orphans = 20;
    assert(paginate(tall, 100) == [Placed(0, 0, 0, 1, 0), Placed(1, 0, 0, 9, 10), Placed(0, 1, 0, 1, 0),
        Placed(1, 1, 9, 9, 10), Placed(0, 2, 0, 1, 0), Placed(1, 2, 18, 2, 10)]);
}

@("paged.exporter.paginate.everyLineOnce")
@safe pure unittest
{
    import std.random : Mt19937, uniform;

    auto rng = Mt19937(20_261_230);
    foreach (_; 0 .. 300)
    {
        Item[] items;
        foreach (i; 0 .. uniform(1, 15, rng))
        {
            auto item = textItem(uniform(1, 25, rng), uniform(1, 4, rng), uniform(1, 4, rng));
            item.before = uniform(0, 20, rng);
            item.padTop = uniform(0, 5, rng);
            item.padBottom = uniform(0, 5, rng);
            item.keepWithNext = uniform(0, 4, rng) == 0;
            items ~= item;
        }
        const height = uniform(30, 200, rng);
        size_t item, page;
        uint line;
        float y = 0;
        foreach (p; paginate(items, height))
        {
            assert(p.item == item && p.from == line && p.count > 0 && p.page >= page && p.page <= page + 1);
            y = p.page == page ? y : 0;
            assert(p.y >= y - 0.02f, "nothing overlaps");
            page = p.page;
            line += p.count;
            const last = line == items[item].lines;
            y = p.y + (p.from ? 0 : items[item].padTop) + p.count * 10 + (last ? items[item].padBottom : 0);
            assert(y <= height + 0.1f || p.count == 1, "nothing leaves the page but a line no page holds");
            if (last)
            {
                ++item;
                line = 0;
            }
        }
        assert(item == items.length);
    }
}
