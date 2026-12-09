/**
A compact CommonMark + GFM block and inline parser: the subset of `marked`'s
lexer (with `gfm: true`) the Markdown chat paints. Pretext lexes with
`marked`; this module returns the same tree shapes the chat's model reads.

Why hand-written and not `sparkles.syntax`'s tree-sitter Markdown model: the
chat parses every message of a 100,000-message thread before its first
frame, and needs only paragraphs, headings, fences, lists, quotes, rules,
tables, block HTML and the inline marks. A direct line scanner with
CommonMark's delimiter-run algorithm does that in a few microseconds a
message, with no grammar to load at run time ($SPARKLES_TS_GRAMMAR_PATH)
and no tree to walk and copy out.

Blocks: ATX and setext headings, fenced and indented code, block quotes
(with lazy continuation), bullet, ordered and task lists (nesting by
indentation), thematic breaks, GFM tables, and HTML blocks (a known block
tag, or a line holding one tag). Inlines: code spans, emphasis and strong
emphasis by CommonMark's delimiter rules (`*`, `_`), GFM strikethrough
(`~`, `~~`), inline links and images, autolinks (`<…>` and GFM's bare
`http(s)://` and `www.`), backslash escapes, hard breaks, inline HTML (kept
as text). Not covered: reference links, entities, footnotes.
*/
module chat_markdown;

import std.algorithm : canFind, startsWith;
import std.array : join, replace;
import std.string : strip, stripLeft, stripRight;
import std.uni : isPunctuation, isSymbol, isWhite;
import std.utf : decode, strideBack;

@safe:

/// Inline marks, as bits.
enum Mark : ubyte
{
    bold = 1,
    italic = 2,
    strike = 4,
}

/// What an inline run is.
enum InlineKind : ubyte
{
    text,
    /// A code span.
    code,
    /// An image: `text` is its alt text (or its source when that is empty).
    image,
    /// A hard line break.
    lineBreak,
}

/// One inline run.
struct MdInline
{
    InlineKind kind;
    /// `Mark` bits.
    ubyte marks;
    string text;
    /// The link it is in (any scheme; the chat keeps only http and https), or null.
    string href;
}

/// What a block is.
enum MdKind : ubyte
{
    paragraph,
    heading,
    code,
    list,
    quote,
    rule,
    table,
    html,
}

/// A list item: its blocks, and its task box.
struct MdItem
{
    MdBlock[] blocks;
    bool task, checked;
}

/// A block of the tree.
struct MdBlock
{
    MdKind kind;
    /// Heading depth (1–6).
    int level;
    /// A paragraph's or heading's inlines.
    MdInline[] inlines;
    /// A code block's or HTML block's text.
    string text;
    /// A quote's blocks.
    MdBlock[] children;
    /// A list's items.
    MdItem[] items;
    bool ordered;
    /// An ordered list's first number.
    int start = 1;
    /// A table's header row then its body rows, as cells of inline source.
    string[][] rows;
}

/// Parses `source` into blocks.
MdBlock[] parseMarkdown(string source)
{
    string[] lines;
    size_t from;
    foreach (i, c; source)
        if (c == '\n')
        {
            lines ~= chomp(source[from .. i]);
            from = i + 1;
        }
    lines ~= chomp(source[from .. $]);
    return parseBlocks(lines);
}

private string chomp(string s) => s.length && s[$ - 1] == '\r' ? s[0 .. $ - 1] : s;

private bool blank(string s)
{
    foreach (c; s)
        if (c != ' ' && c != '\t')
            return false;
    return true;
}

// Leading columns of white space (a tab to the next multiple of 4).
private size_t indentOf(string s)
{
    size_t col;
    foreach (c; s)
    {
        if (c == ' ')
            ++col;
        else if (c == '\t')
            col = (col / 4 + 1) * 4;
        else
            break;
    }
    return col;
}

// `s` without its first `n` columns of indentation.
private string dropIndent(string s, size_t n)
{
    size_t col, i;
    while (i < s.length && col < n && (s[i] == ' ' || s[i] == '\t'))
    {
        col = s[i] == '\t' ? (col / 4 + 1) * 4 : col + 1;
        ++i;
    }
    return s[i .. $];
}

private bool isRule(string s)
{
    if (indentOf(s) > 3)
        return false;
    s = s.stripLeft;
    if (!s.length || !(s[0] == '-' || s[0] == '*' || s[0] == '_'))
        return false;
    const c = s[0];
    size_t n;
    foreach (d; s)
    {
        if (d == c)
            ++n;
        else if (d != ' ' && d != '\t')
            return false;
    }
    return n >= 3;
}

// A fence opener: its character and length, or 0.
private size_t fenceOf(string s, out char c)
{
    if (indentOf(s) > 3)
        return 0;
    s = s.stripLeft;
    if (!s.length || !(s[0] == '`' || s[0] == '~'))
        return 0;
    c = s[0];
    size_t n;
    while (n < s.length && s[n] == c)
        ++n;
    if (n < 3 || c == '`' && s[n .. $].canFind('`'))
        return 0;
    return n;
}

private int atxLevel(string s)
{
    if (indentOf(s) > 3)
        return 0;
    s = s.stripLeft;
    int n;
    while (n < s.length && s[n] == '#')
        ++n;
    if (n < 1 || n > 6 || n < s.length && s[n] != ' ' && s[n] != '\t')
        return 0;
    return n;
}

private string atxText(string s, int level)
{
    s = s.stripLeft[level .. $].strip;
    // An optional closing sequence of #s, after a space.
    size_t end = s.length;
    while (end && s[end - 1] == '#')
        --end;
    if (end == 0)
        return "";
    if (end < s.length && (s[end - 1] == ' ' || s[end - 1] == '\t'))
        s = s[0 .. end].stripRight;
    return s;
}

private bool isQuote(string s) => indentOf(s) <= 3 && s.stripLeft.startsWith(">");

// A list marker: its width, whether ordered, its number and delimiter.
private struct Marker
{
    size_t width; // the marker itself
    size_t content; // columns from the line's start to the item's content
    bool ordered;
    int number;
    char delimiter;
    bool empty; // nothing after the marker
    string rest; // the item's first line, after the marker and its spaces
}

private bool listMarker(string s, out Marker m)
{
    const ind = indentOf(s);
    if (ind > 3)
        return false;
    const t = dropIndent(s, ind);
    if (!t.length)
        return false;
    size_t w;
    if (t[0] == '-' || t[0] == '*' || t[0] == '+')
    {
        m.delimiter = t[0];
        w = 1;
    }
    else
    {
        while (w < t.length && w < 9 && t[w] >= '0' && t[w] <= '9')
            ++w;
        if (w == 0 || w >= t.length || !(t[w] == '.' || t[w] == ')'))
            return false;
        m.ordered = true;
        foreach (c; t[0 .. w])
            m.number = m.number * 10 + (c - '0');
        m.delimiter = t[w];
        ++w;
    }
    if (w < t.length && t[w] != ' ' && t[w] != '\t')
        return false;
    m.width = w;
    const rest = t[w .. $];
    if (blank(rest))
    {
        m.empty = true;
        m.content = ind + w + 1;
        return true;
    }
    size_t spaces = indentOf(rest);
    if (spaces > 4)
        spaces = 1; // indented code inside the item: the content starts after one space
    m.content = ind + w + spaces;
    m.rest = dropIndent(rest, spaces);
    return true;
}

private immutable string[] blockTags = ["address", "article", "aside", "base", "basefont", "blockquote", "body",
    "caption", "center", "col", "colgroup", "dd", "details", "dialog", "dir", "div", "dl", "dt", "fieldset",
    "figcaption", "figure", "footer", "form", "frame", "frameset", "h1", "h2", "h3", "h4", "h5", "h6", "head",
    "header", "hr", "html", "iframe", "legend", "li", "link", "main", "menu", "menuitem", "nav", "noframes", "ol",
    "optgroup", "option", "p", "param", "pre", "search", "section", "summary", "table", "tbody", "td", "tfoot", "th",
    "thead", "title", "tr", "track", "ul"];

// An HTML block start: 1 for a block tag or comment (interrupts a paragraph),
// 2 for a line holding one complete tag, 0 for none.
private int htmlStart(string s)
{
    if (indentOf(s) > 3)
        return 0;
    s = s.strip;
    if (s.length < 2 || s[0] != '<')
        return 0;
    if (s.startsWith("<!--") || s.startsWith("<?") || s.startsWith("<!"))
        return 1;
    size_t i = 1;
    if (s[i] == '/')
        ++i;
    const nameStart = i;
    while (i < s.length && (s[i] >= 'a' && s[i] <= 'z' || s[i] >= 'A' && s[i] <= 'Z' || s[i] >= '0' && s[i] <= '9'
            || i > nameStart && s[i] == '-'))
        ++i;
    if (i == nameStart || !(s[nameStart] >= 'a' && s[nameStart] <= 'z' || s[nameStart] >= 'A' && s[nameStart] <= 'Z'))
        return 0;
    import std.uni : toLower;
    const name = s[nameStart .. i].toLower;
    if (i == s.length || s[i] == ' ' || s[i] == '>' || s[i] == '/' && i + 1 < s.length && s[i + 1] == '>')
        if (blockTags.canFind(name))
            return 1;
    // A complete open or close tag alone on its line.
    return s[$ - 1] == '>' && !s[1 .. $ - 1].canFind('<') ? 2 : 0;
}

// Whether a line starts a block that ends a paragraph.
private bool interrupts(string s)
{
    char c;
    Marker m;
    return atxLevel(s) || isRule(s) || fenceOf(s, c) || isQuote(s) || htmlStart(s) == 1
        || listMarker(s, m) && !m.empty && (!m.ordered || m.number == 1);
}

private string[] tableCells(string s)
{
    s = s.strip;
    if (s.startsWith("|"))
        s = s[1 .. $];
    if (s.length && s[$ - 1] == '|' && !(s.length > 1 && s[$ - 2] == '\\'))
        s = s[0 .. $ - 1];
    string[] cells;
    size_t from;
    for (size_t i = 0; i < s.length; ++i)
    {
        if (s[i] == '\\' && i + 1 < s.length)
            ++i;
        else if (s[i] == '|')
        {
            cells ~= s[from .. i].strip;
            from = i + 1;
        }
    }
    cells ~= s[from .. $].strip;
    return cells;
}

private bool isDelimiterRow(string s, size_t columns)
{
    if (indentOf(s) > 3 || !s.canFind('-'))
        return false;
    const cells = tableCells(s);
    if (cells.length != columns)
        return false;
    foreach (c; cells)
    {
        string t = c;
        if (t.startsWith(":"))
            t = t[1 .. $];
        if (t.length && t[$ - 1] == ':')
            t = t[0 .. $ - 1];
        if (!t.length)
            return false;
        foreach (d; t)
            if (d != '-')
                return false;
    }
    return true;
}

private MdBlock[] parseBlocks(string[] lines)
{
    MdBlock[] blocks;
    size_t i;
    const n = lines.length;
    while (i < n)
    {
        const line = lines[i];
        if (blank(line))
        {
            ++i;
            continue;
        }
        const ind = indentOf(line);
        char fc;
        Marker marker;
        if (ind >= 4)
        {
            // Indented code: until a line indented less, blank lines kept inside.
            string[] code;
            while (i < n && (blank(lines[i]) || indentOf(lines[i]) >= 4))
                code ~= dropIndent(lines[i++], 4);
            while (code.length && blank(code[$ - 1]))
                code = code[0 .. $ - 1];
            blocks ~= MdBlock(MdKind.code, text: code.join("\n"));
            continue;
        }
        if (const len = fenceOf(line, fc))
        {
            string[] code;
            ++i;
            while (i < n)
            {
                char cc;
                const l = lines[i];
                if (indentOf(l) <= 3 && fenceOf(l, cc) >= len && cc == fc
                    && blank(l.stripLeft[fenceOf(l, cc) .. $]))
                {
                    ++i;
                    break;
                }
                code ~= dropIndent(l, ind);
                ++i;
            }
            blocks ~= MdBlock(MdKind.code, text: code.join("\n"));
            continue;
        }
        if (const level = atxLevel(line))
        {
            blocks ~= MdBlock(MdKind.heading, level: level, inlines: parseInline(atxText(line, level)));
            ++i;
            continue;
        }
        if (isRule(line))
        {
            blocks ~= MdBlock(MdKind.rule);
            ++i;
            continue;
        }
        if (isQuote(line))
        {
            string[] inner;
            bool lazyOk;
            while (i < n)
            {
                const l = lines[i];
                if (isQuote(l))
                {
                    string t = l.stripLeft[1 .. $];
                    if (t.startsWith(" "))
                        t = t[1 .. $];
                    inner ~= t;
                    lazyOk = !blank(t);
                }
                else if (lazyOk && !blank(l) && !interrupts(l))
                    inner ~= l; // a lazy continuation line of the quote's paragraph
                else
                    break;
                ++i;
            }
            blocks ~= MdBlock(MdKind.quote, children: parseBlocks(inner));
            continue;
        }
        if (listMarker(line, marker))
        {
            i = parseList(lines, i, marker, blocks);
            continue;
        }
        if (const kind = htmlStart(line))
        {
            string[] html;
            while (i < n && !blank(lines[i]))
                html ~= lines[i++];
            blocks ~= MdBlock(MdKind.html, text: html.join("\n"));
            continue;
        }
        if (line.canFind('|') && i + 1 < n)
        {
            auto header = tableCells(line);
            if (isDelimiterRow(lines[i + 1], header.length))
            {
                string[][] rows = [header];
                i += 2;
                while (i < n && !blank(lines[i]) && !interrupts(lines[i]))
                {
                    auto cells = tableCells(lines[i++]);
                    cells.length = header.length;
                    rows ~= cells;
                }
                blocks ~= MdBlock(MdKind.table, rows: rows);
                continue;
            }
        }
        // A paragraph, perhaps a setext heading.
        string[] para = [line.stripLeft];
        ++i;
        int setext;
        while (i < n && !blank(lines[i]))
        {
            const l = lines[i];
            if (indentOf(l) <= 3)
            {
                const t = l.strip;
                if (t.length && (t[0] == '=' || t[0] == '-'))
                {
                    bool all = true;
                    foreach (c; t)
                        all &= c == t[0];
                    if (all)
                    {
                        setext = t[0] == '=' ? 1 : 2;
                        ++i;
                        break;
                    }
                }
            }
            if (interrupts(l))
                break;
            para ~= l.stripLeft;
            ++i;
        }
        const text = para.join("\n").stripRight;
        blocks ~= setext ? MdBlock(MdKind.heading, level: setext, inlines: parseInline(text))
            : MdBlock(MdKind.paragraph, inlines: parseInline(text));
    }
    return blocks;
}

// A list from line `i`, whose marker is `first`; returns the line after it.
private size_t parseList(string[] lines, size_t i, Marker first, ref MdBlock[] blocks)
{
    MdBlock list = MdBlock(MdKind.list, ordered: first.ordered, start: first.number);
    const n = lines.length;
    Marker m = first;
    while (true)
    {
        // The item's lines, without its marker and indentation.
        const line = lines[i];
        string[] item = [m.empty ? "" : m.rest];
        ++i;
        bool lastBlank = m.empty;
        Marker other;
        while (i < n)
        {
            const l = lines[i];
            if (blank(l))
            {
                item ~= "";
                lastBlank = true;
            }
            else if (indentOf(l) >= m.content)
            {
                item ~= dropIndent(l, m.content);
                lastBlank = false;
            }
            else if (!lastBlank && !interrupts(l) && !isRule(l) && !listMarker(l, other))
                item ~= l.stripLeft; // a lazy continuation line
            else
                break;
            ++i;
        }
        // Blank lines after the item belong between items, not in it.
        size_t back;
        while (item.length > 1 && blank(item[$ - 1]))
        {
            item = item[0 .. $ - 1];
            ++back;
        }
        MdItem it;
        string head = item[0];
        if (head.length >= 3 && head[0] == '[' && (head[1] == ' ' || head[1] == 'x' || head[1] == 'X')
            && head[2] == ']' && (head.length == 3 || head[3] == ' ' || head[3] == '\t'))
        {
            it.task = true;
            it.checked = head[1] != ' ';
            item[0] = head.length > 3 ? head[4 .. $] : "";
        }
        it.blocks = parseBlocks(item);
        list.items ~= it;
        // Another item of the same list?
        Marker next;
        if (i < n && !isRule(lines[i]) && listMarker(lines[i], next) && next.ordered == first.ordered
            && next.delimiter == first.delimiter)
        {
            m = next;
            continue;
        }
        break;
    }
    blocks ~= list;
    return i;
}

// ---------------------------------------------------------------------------
// Inlines

private enum Node : ubyte
{
    text,
    code,
    delimiter,
    bracket, // `[` or `![`, until matched
    linkOpen,
    linkClose,
    image,
    lineBreak,
    gone, // consumed (an image's content)
}

private struct INode
{
    Node kind;
    string text;
    string href;
    // Delimiter runs
    char delim;
    int count, origCount;
    bool canOpen, canClose, active = true;
    ubyte[] opens, closes;
    // Brackets
    bool image;
}

private bool asciiPunct(dchar c)
    => c < 0x80 && (c >= '!' && c <= '/' || c >= ':' && c <= '@' || c >= '[' && c <= '`' || c >= '{' && c <= '~');

private bool punct(dchar c) => asciiPunct(c) || c >= 0x80 && (isPunctuation(c) || isSymbol(c));

private bool space(dchar c) => c == 0 || isWhite(c);

/// Parses a paragraph's or heading's text into inline runs.
MdInline[] parseInline(string s)
{
    INode[] nodes;
    string pending;
    size_t textFrom;
    size_t i;

    void flush(size_t to)
    {
        if (to > textFrom)
            nodes ~= INode(Node.text, s[textFrom .. to]);
    }

    while (i < s.length)
    {
        const c = s[i];
        if (c == '\\' && i + 1 < s.length)
        {
            if (s[i + 1] == '\n')
            {
                flush(i);
                nodes ~= INode(Node.lineBreak);
                i += 2;
                textFrom = i;
                continue;
            }
            if (asciiPunct(s[i + 1]))
            {
                flush(i);
                nodes ~= INode(Node.text, s[i + 1 .. i + 2]);
                i += 2;
                textFrom = i;
                continue;
            }
        }
        if (c == '\n')
        {
            // Spaces before a newline: two or more make a hard break.
            size_t sp = i;
            while (sp > textFrom && s[sp - 1] == ' ')
                --sp;
            flush(sp);
            if (i - sp >= 2)
                nodes ~= INode(Node.lineBreak);
            else
                nodes ~= INode(Node.text, "\n");
            ++i;
            while (i < s.length && s[i] == ' ')
                ++i;
            textFrom = i;
            continue;
        }
        if (c == '`')
        {
            size_t run;
            while (i + run < s.length && s[i + run] == '`')
                ++run;
            // The closing run of the same length.
            size_t j = i + run;
            bool found;
            while (j < s.length)
            {
                if (s[j] != '`')
                {
                    ++j;
                    continue;
                }
                size_t r2;
                while (j + r2 < s.length && s[j + r2] == '`')
                    ++r2;
                if (r2 == run)
                {
                    found = true;
                    break;
                }
                j += r2;
            }
            if (found)
            {
                flush(i);
                string code = s[i + run .. j].replace("\n", " ");
                if (code.length >= 2 && code[0] == ' ' && code[$ - 1] == ' ' && !blank(code))
                    code = code[1 .. $ - 1];
                nodes ~= INode(Node.code, code);
                i = j + run;
                textFrom = i;
            }
            else
                i += run;
            continue;
        }
        if (c == '*' || c == '_' || c == '~')
        {
            size_t run;
            while (i + run < s.length && s[i + run] == c)
                ++run;
            dchar before = 0, after = 0;
            if (i > 0)
            {
                size_t k = i - strideBack(s, i);
                before = decode(s, k);
            }
            if (i + run < s.length)
            {
                size_t k = i + run;
                after = decode(s, k);
            }
            const left = !space(after) && (!punct(after) || space(before) || punct(before));
            const right = !space(before) && (!punct(before) || space(after) || punct(after));
            flush(i);
            INode d = INode(Node.delimiter, s[i .. i + run]);
            d.delim = c;
            d.count = d.origCount = cast(int) run;
            if (c == '_')
            {
                d.canOpen = left && (!right || punct(before));
                d.canClose = right && (!left || punct(after));
            }
            else
            {
                d.canOpen = left;
                d.canClose = right;
            }
            if (c == '~' && run > 2)
                d.canOpen = d.canClose = false;
            nodes ~= d;
            i += run;
            textFrom = i;
            continue;
        }
        if (c == '!' && i + 1 < s.length && s[i + 1] == '[')
        {
            flush(i);
            INode b = INode(Node.bracket, "![");
            b.image = true;
            nodes ~= b;
            i += 2;
            textFrom = i;
            continue;
        }
        if (c == '[')
        {
            flush(i);
            nodes ~= INode(Node.bracket, "[");
            ++i;
            textFrom = i;
            continue;
        }
        if (c == ']')
        {
            flush(i);
            i = closeBracket(s, i, nodes);
            textFrom = i;
            continue;
        }
        if (c == '<')
        {
            if (const end = autolinkOrHtml(s, i, nodes, &flush))
            {
                i = end;
                textFrom = i;
                continue;
            }
        }
        if ((c == 'h' || c == 'w') && (i == 0 || bareLinkMayFollow(s[i - 1])) && !insideLink(nodes))
        {
            const end = bareUrlEnd(s, i);
            if (end > i)
            {
                flush(i);
                const url = s[i .. end];
                nodes ~= INode(Node.linkOpen, href: c == 'w' ? "http://" ~ url : url);
                nodes ~= INode(Node.text, url);
                nodes ~= INode(Node.linkClose);
                i = end;
                textFrom = i;
                continue;
            }
        }
        ++i;
    }
    flush(s.length);
    processEmphasis(nodes, 0);
    return flatten(nodes);
}

private bool bareLinkMayFollow(char c) => c == ' ' || c == '\t' || c == '\n' || c == '*' || c == '_' || c == '~'
    || c == '(';

private bool insideLink(const INode[] nodes)
{
    int depth;
    foreach (ref n; nodes)
        depth += n.kind == Node.linkOpen ? 1 : n.kind == Node.linkClose ? -1 : 0;
    foreach (ref n; nodes)
        if (n.kind == Node.bracket && n.active)
            return true;
    return depth > 0;
}

// GFM's extended autolink: `http://`, `https://` or `www.`, to white space or
// `<`, less trailing punctuation and an unbalanced `)`.
private size_t bareUrlEnd(string s, size_t i)
{
    const t = s[i .. $];
    size_t start;
    if (t.startsWith("https://"))
        start = 8;
    else if (t.startsWith("http://"))
        start = 7;
    else if (t.startsWith("www."))
        start = 4;
    else
        return i;
    size_t e = start;
    while (e < t.length && t[e] != ' ' && t[e] != '\t' && t[e] != '\n' && t[e] != '<')
        ++e;
    if (e == start)
        return i;
    while (e > start)
    {
        const c = t[e - 1];
        if (c == '?' || c == '!' || c == '.' || c == ',' || c == ':' || c == '*' || c == '_' || c == '~'
            || c == '\'' || c == '"')
            --e;
        else if (c == ')')
        {
            int open, close;
            foreach (d; t[0 .. e])
                open += d == '(', close += d == ')';
            if (close > open)
                --e;
            else
                break;
        }
        else
            break;
    }
    // A domain needs a dot-separated label.
    return t[start .. e].canFind('.') || start != 4 && e > start ? i + e : i;
}

private size_t autolinkOrHtml(string s, size_t i, ref INode[] nodes, scope void delegate(size_t) @safe flush)
{
    size_t e = i + 1;
    while (e < s.length && s[e] != '>' && s[e] != '<' && s[e] != '\n' && s[e] != ' ')
        ++e;
    if (e < s.length && s[e] == '>')
    {
        const inner = s[i + 1 .. e];
        if (inner.startsWith("http://") || inner.startsWith("https://") || inner.startsWith("mailto:"))
        {
            flush(i);
            nodes ~= INode(Node.linkOpen, href: inner);
            nodes ~= INode(Node.text, inner);
            nodes ~= INode(Node.linkClose);
            return e + 1;
        }
    }
    // An inline tag or comment: kept as text, never a delimiter.
    if (i + 1 < s.length && (s[i + 1] == '/' || s[i + 1] == '!' || s[i + 1] >= 'a' && s[i + 1] <= 'z'
            || s[i + 1] >= 'A' && s[i + 1] <= 'Z'))
    {
        size_t t = i + 1;
        while (t < s.length && s[t] != '>' && s[t] != '<')
            ++t;
        if (t < s.length && s[t] == '>')
        {
            flush(i);
            nodes ~= INode(Node.text, s[i .. t + 1]);
            return t + 1;
        }
    }
    return 0;
}

// `]` at `i`: a link or image if an open bracket matches and `(dest)` follows.
private size_t closeBracket(string s, size_t i, ref INode[] nodes)
{
    ptrdiff_t opener = -1;
    foreach_reverse (k, ref n; nodes)
        if (n.kind == Node.bracket)
        {
            opener = k;
            break;
        }
    if (opener < 0)
    {
        nodes ~= INode(Node.text, "]");
        return i + 1;
    }
    if (!nodes[opener].active)
    {
        nodes[opener].kind = Node.text;
        nodes ~= INode(Node.text, "]");
        return i + 1;
    }
    // An inline destination: `(url)`, `(<url>)`, `(url "title")`.
    size_t j = i + 1;
    string href;
    bool ok;
    if (j < s.length && s[j] == '(')
    {
        ++j;
        while (j < s.length && (s[j] == ' ' || s[j] == '\n'))
            ++j;
        size_t from = j;
        if (j < s.length && s[j] == '<')
        {
            ++from;
            while (j < s.length && s[j] != '>' && s[j] != '\n')
                ++j;
            href = s[from .. j < s.length ? j : $];
            if (j < s.length)
                ++j;
        }
        else
        {
            int depth;
            while (j < s.length && s[j] != ' ' && s[j] != '\n')
            {
                if (s[j] == '\\' && j + 1 < s.length)
                    ++j;
                else if (s[j] == '(')
                    ++depth;
                else if (s[j] == ')')
                {
                    if (depth == 0)
                        break;
                    --depth;
                }
                ++j;
            }
            href = s[from .. j];
        }
        while (j < s.length && (s[j] == ' ' || s[j] == '\n'))
            ++j;
        if (j < s.length && (s[j] == '"' || s[j] == '\'' || s[j] == '('))
        {
            const close = s[j] == '(' ? ')' : s[j];
            ++j;
            while (j < s.length && s[j] != close)
                ++j;
            if (j < s.length)
                ++j;
            while (j < s.length && (s[j] == ' ' || s[j] == '\n'))
                ++j;
        }
        ok = j < s.length && s[j] == ')';
    }
    if (!ok)
    {
        nodes[opener].kind = Node.text;
        nodes ~= INode(Node.text, "]");
        return i + 1;
    }
    processEmphasis(nodes, opener + 1);
    if (nodes[opener].image)
    {
        // The alt text: the content's plain text.
        string alt;
        foreach (ref n; nodes[opener + 1 .. $])
        {
            alt ~= plainText(n);
            n.kind = Node.gone;
        }
        nodes[opener].kind = Node.image;
        nodes[opener].text = alt.length ? alt : href;
    }
    else
    {
        nodes[opener].kind = Node.linkOpen;
        nodes[opener].href = href;
        nodes ~= INode(Node.linkClose);
        // No links inside links: earlier openers become text.
        foreach (ref n; nodes[0 .. opener])
            if (n.kind == Node.bracket && !n.image)
                n.active = false;
    }
    return j + 1;
}

private string plainText(const INode n)
{
    final switch (n.kind)
    {
    case Node.text:
    case Node.code:
    case Node.image:
        return n.text;
    case Node.delimiter:
        return n.text[0 .. n.count];
    case Node.bracket:
        return n.text;
    case Node.lineBreak:
        return "\n";
    case Node.linkOpen:
    case Node.linkClose:
    case Node.gone:
        return "";
    }
}

// CommonMark's "process emphasis", over the delimiter runs from `bottom`.
private void processEmphasis(INode[] nodes, size_t bottom)
{
    size_t[3] openersBottom = bottom; // per delimiter character
    static size_t slot(char c) => c == '*' ? 0 : c == '_' ? 1 : 2;
    for (size_t ci = bottom; ci < nodes.length; ++ci)
    {
        auto closer = &nodes[ci];
        if (closer.kind != Node.delimiter || !closer.canClose || closer.count == 0)
            continue;
        bool found;
        ptrdiff_t oi = ci;
        while (--oi >= cast(ptrdiff_t) openersBottom[slot(closer.delim)])
        {
            auto opener = &nodes[oi];
            if (opener.kind != Node.delimiter || opener.delim != closer.delim || !opener.canOpen
                || opener.count == 0 || !opener.active)
                continue;
            if (closer.delim == '~')
            {
                if (opener.count != closer.count)
                    continue;
            }
            else if ((opener.canClose || closer.canOpen) && (opener.origCount + closer.origCount) % 3 == 0
                && !(opener.origCount % 3 == 0 && closer.origCount % 3 == 0))
                continue;
            found = true;
            break;
        }
        if (!found)
        {
            openersBottom[slot(closer.delim)] = ci;
            continue;
        }
        auto opener = &nodes[oi];
        ubyte mark;
        int use;
        if (closer.delim == '~')
        {
            mark = Mark.strike;
            use = closer.count;
        }
        else
        {
            use = closer.count >= 2 && opener.count >= 2 ? 2 : 1;
            mark = use == 2 ? Mark.bold : Mark.italic;
        }
        opener.count -= use;
        closer.count -= use;
        opener.opens = mark ~ opener.opens; // outer marks are found later and open first
        closer.closes ~= mark;
        // Delimiters between them can no longer match.
        foreach (ref d; nodes[oi + 1 .. ci])
            if (d.kind == Node.delimiter)
                d.active = false;
        if (closer.count > 0)
            --ci; // the same closer again
    }
}

private MdInline[] flatten(INode[] nodes)
{
    MdInline[] out_;
    int[3] depth; // bold, italic, strike
    string[] links;
    ubyte marks()
    {
        ubyte m;
        if (depth[0] > 0)
            m |= Mark.bold;
        if (depth[1] > 0)
            m |= Mark.italic;
        if (depth[2] > 0)
            m |= Mark.strike;
        return m;
    }
    void emit(InlineKind kind, string text)
    {
        if (kind == InlineKind.text && !text.length)
            return;
        const href = links.length ? links[$ - 1] : null;
        const m = kind == InlineKind.text ? marks : 0;
        if (kind == InlineKind.text && out_.length && out_[$ - 1].kind == InlineKind.text && out_[$ - 1].marks == m
            && out_[$ - 1].href is href)
            out_[$ - 1].text ~= text;
        else
            out_ ~= MdInline(kind, m, text, kind == InlineKind.text ? href : null);
    }
    static size_t index(ubyte mark) => mark == Mark.bold ? 0 : mark == Mark.italic ? 1 : 2;
    foreach (ref n; nodes)
    {
        final switch (n.kind)
        {
        case Node.text:
            emit(InlineKind.text, n.text);
            break;
        case Node.bracket:
            emit(InlineKind.text, n.text);
            break;
        case Node.code:
            emit(InlineKind.code, n.text);
            break;
        case Node.image:
            emit(InlineKind.image, n.text);
            break;
        case Node.lineBreak:
            emit(InlineKind.lineBreak, null);
            break;
        case Node.delimiter:
            foreach (m; n.closes)
                --depth[index(m)];
            emit(InlineKind.text, n.text[0 .. n.count]);
            foreach (m; n.opens)
                ++depth[index(m)];
            break;
        case Node.linkOpen:
            links ~= n.href;
            break;
        case Node.linkClose:
            if (links.length)
                links = links[0 .. $ - 1];
            break;
        case Node.gone:
            break;
        }
    }
    return out_;
}

/// The plain text of a table cell's inline source: what pretext's `formatTable` writes.
string inlinePlainText(string source)
{
    string s;
    foreach (ref r; parseInline(source))
        s ~= r.kind == InlineKind.lineBreak ? "\n" : r.text;
    return s;
}

version (unittest)
{
    private MdInline t(string text, ubyte marks = 0, string href = null)
        => MdInline(InlineKind.text, marks, text, href);
}

///
@("chatMarkdown.parseInline.marks")
@safe unittest
{
    assert(parseInline("a **b** c") == [t("a "), t("b", Mark.bold), t(" c")]);
    assert(parseInline("***x***") == [t("x", Mark.bold | Mark.italic)]);
    assert(parseInline("~~gone~~ and _it_") == [t("gone", Mark.strike), t(" and "), t("it", Mark.italic)]);
    assert(parseInline("snake_case_name") == [t("snake_case_name")]);
    assert(parseInline("**unclosed") == [t("**unclosed")]);
    assert(parseInline("a `b *c*` d")[1] == MdInline(InlineKind.code, 0, "b *c*"));
}

@("chatMarkdown.parseInline.linksAndImages")
@safe unittest
{
    assert(parseInline("see [Pretext](https://x.dev/a_b) now")
        == [t("see "), t("Pretext", 0, "https://x.dev/a_b"), t(" now")]);
    assert(parseInline("![diagram](https://e.com/m.png)") == [MdInline(InlineKind.image, 0, "diagram")]);
    assert(parseInline("URLs like https://example.com/q3?lang=ar&mode=full.")
        == [t("URLs like "), t("https://example.com/q3?lang=ar&mode=full", 0, "https://example.com/q3?lang=ar&mode=full"),
            t(".")]);
    assert(parseInline("[not a link] (x)") == [t("[not a link] (x)")]);
    assert(parseInline("**[b](http://e.com)**") == [t("b", Mark.bold, "http://e.com")]);
}

@("chatMarkdown.parseInline.escapesAndBreaks")
@safe unittest
{
    assert(parseInline(`quote like \"ship it\".`) == [t(`quote like "ship it".`)]);
    assert(parseInline("one  \ntwo") == [t("one"), MdInline(InlineKind.lineBreak), t("two")]);
    assert(parseInline("one\ntwo") == [t("one\ntwo")]);
    assert(parseInline("<b>x</b>") == [t("<b>x</b>")]);
}

@("chatMarkdown.parseMarkdown.blocks")
@safe unittest
{
    const b = parseMarkdown("### Head\n\npara one\nstill\n\n```ts\nconst a = 1\n  b\n```\n\n---\n\n> quote\nlazy\n>\n> two");
    assert(b.length == 5);
    assert(b[0].kind == MdKind.heading && b[0].level == 3 && b[0].inlines == [t("Head")]);
    assert(b[1].kind == MdKind.paragraph && b[1].inlines == [t("para one\nstill")]);
    assert(b[2].kind == MdKind.code && b[2].text == "const a = 1\n  b");
    assert(b[3].kind == MdKind.rule);
    assert(b[4].kind == MdKind.quote && b[4].children.length == 2);
    assert(b[4].children[0].inlines == [t("quote\nlazy")]);
}

@("chatMarkdown.parseMarkdown.lists")
@safe unittest
{
    const b = parseMarkdown("Things:\n\n- top\n- nested\n  - inner one\n  - inner two\n- last\n\n3. three\n4. four\n\n- [x] done\n- [ ] todo");
    assert(b.length == 4);
    assert(b[1].kind == MdKind.list && !b[1].ordered && b[1].items.length == 3);
    assert(b[1].items[1].blocks.length == 2 && b[1].items[1].blocks[1].kind == MdKind.list);
    assert(b[1].items[1].blocks[1].items.length == 2);
    assert(b[2].ordered && b[2].start == 3 && b[2].items.length == 2);
    assert(b[3].items[0].task && b[3].items[0].checked && !b[3].items[1].checked);
    assert(b[3].items[1].blocks[0].inlines == [t("todo")]);
}

@("chatMarkdown.parseMarkdown.tableAndHtml")
@safe unittest
{
    const b = parseMarkdown("<aside>Escaped HTML.</aside>\n\n| a | **b** |\n|---|:-:|\n| 1 | `2` |\n\nafter");
    assert(b.length == 3);
    assert(b[0].kind == MdKind.html && b[0].text == "<aside>Escaped HTML.</aside>");
    assert(b[1].kind == MdKind.table && b[1].rows == [["a", "**b**"], ["1", "`2`"]]);
    assert(inlinePlainText(b[1].rows[0][1]) == "b");
    assert(b[2].kind == MdKind.paragraph);
}
