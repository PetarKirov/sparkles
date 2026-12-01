/**
 * The fixture model: a tree of elements, each with ordered attributes, an
 * ordered inline style and children that are elements or text runs.
 *
 * It is the language-neutral form of a fixture (`SCHEMA.md`, "fixture"):
 * every corpus is translated into it, the renderer turns it into the HTML a
 * browser lays out, and an engine under test builds its own tree from it
 * without parsing HTML or CSS declarations.
 */
module oracle.fixture;

import std.algorithm : canFind, map, startsWith;
import std.array : appender, join;
import std.ascii : isAlpha, isAlphaNum, isWhite, toLower;
import std.conv : to;
import std.json : JSONType, JSONValue;
import std.string : strip;

/// A `name: value` pair, in source order.
struct Decl
{
    string name;
    string value;
}

/// The author declarations of one of an element's pseudo-elements (`::first-letter`, `::first-line`, …).
struct Pseudo
{
    string selector; /// the pseudo-element, `::name` (a legacy `:first-line` is written `::first-line`)
    Decl[] style; /// its cascaded declarations, in the element's `style` form
}

/// One element of a fixture tree.
struct Element
{
    string tag = "div";
    Decl[] attrs; /// every attribute but `style`, in source order
    Decl[] style; /// the inline style, one declaration per entry, in source order
    Child[] children;
    Pseudo[] pseudo; /// pseudo-element rules (harvested pages only); rendered as a `<style>` before the body

    /// The value of style property `name` (the last declaration wins), or null.
    string styleOf(string name) const @safe pure nothrow
    {
        string v;
        foreach (d; style)
            if (d.name == name)
                v = d.value;
        return v;
    }

    /// The value of attribute `name`, or null.
    string attr(string name) const @safe pure nothrow
    {
        foreach (d; attrs)
            if (d.name == name)
                return d.value;
        return null;
    }
}

/// A child: an element, or a text run (never whitespace-only).
struct Child
{
    Element* element; /// null for text
    string text;
}

/// The elements of a tree in pre-order, and each one's parent index (-1 for the root).
struct Flat
{
    const(Element)*[] elements;
    int[] parents;
}

/// Flattens `root` in pre-order: the order of every node list in a golden.
Flat flatten(ref const Element root) @safe pure nothrow
{
    Flat f;
    void walk(const(Element)* e, int parent) @safe pure nothrow
    {
        const self = cast(int) f.elements.length;
        f.elements ~= e;
        f.parents ~= parent;
        foreach (ref c; e.children)
            if (c.element !is null)
                walk(c.element, self);
    }

    walk(() @trusted { return &root; }(), -1); // the tree outlives the Flat: it is the caller's
    return f;
}

// ---------------------------------------------------------------- CSS

/// Splits an inline style into declarations (`;` outside quotes and parentheses).
Decl[] parseStyle(string s) @safe pure
{
    Decl[] out_;
    size_t start = 0;
    int depth = 0;
    char quote = 0;
    void emit(size_t end)
    {
        auto decl = s[start .. end].strip;
        start = end + 1;
        if (decl.length == 0)
            return;
        foreach (i, ch; decl)
            if (ch == ':')
            {
                out_ ~= Decl(decl[0 .. i].strip.toLowerAscii, decl[i + 1 .. $].strip);
                return;
            }
    }

    foreach (i, ch; s)
    {
        if (quote)
        {
            if (ch == quote)
                quote = 0;
        }
        else if (ch == '"' || ch == '\'')
            quote = ch;
        else if (ch == '(')
            depth++;
        else if (ch == ')')
            depth--;
        else if (ch == ';' && depth == 0)
            emit(i);
    }
    emit(s.length);
    return out_;
}

private string toLowerAscii(string s) @safe pure
{
    auto b = appender!string;
    foreach (ch; s)
        b.put(toLower(ch));
    return b[];
}

@("fixture.parseStyle.basic")
@safe pure unittest
{
    const d = parseStyle(`display: grid; grid-template-areas: "a b" 'c;d'; width: calc(1px + 2%) ;`);
    assert(d.length == 3);
    assert(d[1] == Decl("grid-template-areas", `"a b" 'c;d'`));
    assert(d[2] == Decl("width", "calc(1px + 2%)"));
}

// ---------------------------------------------------------------- HTML

/// A parse failure: the input is outside the HTML subset the parser reads.
class FixtureParseException : Exception
{
    this(string msg, string file = __FILE__, size_t line = __LINE__) @safe pure nothrow
    {
        super(msg, file, line);
    }
}

/**
 * Parses an HTML fragment of elements, text and comments into its top-level
 * elements, following the HTML parsing rules this subset needs: character
 * references (named ones the corpora use, numeric ones), quoted and unquoted
 * attributes, a tag left open at the end of input dropped with everything
 * after it (HTML's "eof-in-tag"), unclosed elements closed at the end.
 * Whitespace-only text is dropped (it lays out as nothing in a grid or flex
 * container, which every fixture container is).
 */
Element*[] parseHtml(string s)
{
    Element*[] roots;
    Element*[] stack;
    size_t i = 0;
    auto text = appender!string;

    void flushText()
    {
        auto t = text[];
        text = appender!string;
        if (t.length == 0 || isAllWhite(t))
            return;
        if (stack.length == 0)
            return; // top-level text: not part of any fixture
        stack[$ - 1].children ~= Child(null, collapseEdges(t));
    }

    while (i < s.length)
    {
        if (s[i] == '<')
        {
            if (s[i .. $].startsWith("<!--"))
            {
                flushText();
                const end = indexFrom(s, "-->", i + 4);
                i = end == size_t.max ? s.length : end + 3;
                continue;
            }
            if (i + 1 < s.length && s[i + 1] == '/')
            {
                flushText();
                const end = indexFrom(s, ">", i);
                if (end == size_t.max)
                    break; // eof-in-tag
                const name = s[i + 2 .. end].strip.toLowerAscii;
                i = end + 1;
                foreach_reverse (k, e; stack)
                    if (e.tag == name)
                    {
                        stack = stack[0 .. k];
                        break;
                    }
                continue;
            }
            if (i + 1 < s.length && isAlpha(s[i + 1]))
            {
                flushText();
                Element* e = new Element;
                size_t j = i + 1;
                while (j < s.length && (isAlphaNum(s[j]) || s[j] == '-'))
                    j++;
                e.tag = s[i + 1 .. j].toLowerAscii;
                bool selfClosing = false, complete = false;
                while (j < s.length)
                {
                    while (j < s.length && isWhite(s[j]))
                        j++;
                    if (j >= s.length)
                        break;
                    if (s[j] == '>')
                    {
                        complete = true;
                        j++;
                        break;
                    }
                    if (s[j] == '/')
                    {
                        selfClosing = true;
                        j++;
                        continue;
                    }
                    size_t k = j;
                    while (k < s.length && !isWhite(s[k]) && s[k] != '=' && s[k] != '>' && s[k] != '/')
                        k++;
                    const aname = s[j .. k].toLowerAscii;
                    j = k;
                    while (j < s.length && isWhite(s[j]))
                        j++;
                    string value;
                    if (j < s.length && s[j] == '=')
                    {
                        j++;
                        while (j < s.length && isWhite(s[j]))
                            j++;
                        if (j < s.length && (s[j] == '"' || s[j] == '\''))
                        {
                            const q = s[j];
                            const end = indexFrom(s, [q], j + 1);
                            if (end == size_t.max)
                            {
                                j = s.length; // eof in attribute value: the tag is dropped
                                break;
                            }
                            value = decodeEntities(s[j + 1 .. end]);
                            j = end + 1;
                        }
                        else
                        {
                            k = j;
                            while (k < s.length && !isWhite(s[k]) && s[k] != '>')
                                k++;
                            value = decodeEntities(s[j .. k]);
                            j = k;
                        }
                    }
                    if (aname == "style")
                        e.style = parseStyle(value);
                    else if (!e.attrs.canFind!(a => a.name == aname))
                        e.attrs ~= Decl(aname, value);
                }
                if (!complete)
                    break; // eof-in-tag: drop the tag and stop
                i = j;
                if (stack.length)
                    stack[$ - 1].children ~= Child(e, null);
                else
                    roots ~= e;
                if (!selfClosing && !isVoid(e.tag))
                    stack ~= e;
                continue;
            }
        }
        if (s[i] == '&')
        {
            size_t used;
            text.put(decodeOne(s[i .. $], used));
            i += used;
            continue;
        }
        text.put(s[i]);
        i++;
    }
    flushText();
    return roots;
}

/// A fixture document's `#test-root`, and the `.viewport` wrapper around it (its children dropped), if any.
struct TestRoot
{
    Element* root;
    Element* viewport;
}

/// The element with `id="test-root"` in an HTML document's body, and its viewport wrapper.
TestRoot parseTestRoot(string html)
{
    import std.string : indexOf;

    auto b = html.indexOf("<body");
    string body_ = html;
    if (b >= 0)
    {
        const gt = indexFrom(html, ">", b);
        body_ = html[gt + 1 .. $];
    }
    foreach (r; parseHtml(body_))
    {
        if (r.attr("id") == "test-root")
            return TestRoot(r, null);
        if (r.attr("class") == "viewport")
            foreach (c; r.children)
                if (c.element !is null && c.element.attr("id") == "test-root")
                {
                    auto v = new Element(r.tag, r.attrs, r.style, null);
                    return TestRoot(c.element, v);
                }
    }
    throw new FixtureParseException("no #test-root element");
}

private bool isVoid(string tag) @safe pure nothrow
    => ["br", "img", "input", "hr", "meta", "link", "wbr"].canFind(tag);

private bool isAllWhite(string s) @safe pure nothrow
{
    foreach (ch; s)
        if (!isWhite(ch))
            return false;
    return true;
}

/// Trims leading and trailing ASCII whitespace and collapses inner runs to one
/// space: what `white-space: normal` lays out.
private string collapseEdges(string s) @safe pure
{
    auto b = appender!string;
    bool white = false;
    foreach (ch; s.strip)
    {
        if (isWhite(ch))
            white = true;
        else
        {
            if (white)
                b.put(' ');
            white = false;
            b.put(ch);
        }
    }
    return b[];
}

private size_t indexFrom(string s, string needle, size_t from) @safe pure nothrow
{
    if (from > s.length)
        return size_t.max;
    foreach (k; from .. s.length)
        if (s[k .. $].startsWith(needle))
            return k;
    return size_t.max;
}

private string decodeEntities(string s)
{
    auto b = appender!string;
    size_t i = 0;
    while (i < s.length)
    {
        if (s[i] == '&')
        {
            size_t used;
            b.put(decodeOne(s[i .. $], used));
            i += used;
        }
        else
            b.put(s[i++]);
    }
    return b[];
}

private string decodeOne(string s, out size_t used)
{
    import std.utf : encode;

    static immutable string[string] named = [
        "ZeroWidthSpace": "​", "amp": "&", "lt": "<", "gt": ">", "quot": `"`,
        "apos": "'", "nbsp": " ",
    ];
    size_t k = 1;
    while (k < s.length && k < 40 && s[k] != ';' && (isAlphaNum(s[k]) || s[k] == '#'))
        k++;
    if (k < s.length && s[k] == ';')
    {
        const name = s[1 .. k];
        dchar cp = 0;
        bool ok = false;
        if (name.length > 1 && name[0] == '#')
        {
            try
            {
                cp = (name[1] == 'x' || name[1] == 'X') ? name[2 .. $].to!uint(16) : name[1 .. $].to!uint;
                ok = true;
            }
            catch (Exception)
            {
            }
        }
        else if (auto p = name in named)
        {
            used = k + 1;
            return *p;
        }
        if (ok)
        {
            char[4] buf;
            const n = encode(buf, cp);
            used = k + 1;
            return buf[0 .. n].idup;
        }
    }
    used = 1;
    return "&";
}

@("fixture.parseHtml.eofInTag")
unittest
{
    auto roots = parseHtml(`<div id="test-root" style="display: grid">`
        ~ `<div style="grid-row: 1"></div>`
        ~ `<div style="grid-row: 1; overflow: hidden;>HH&ZeroWidthSpace;HH</div></div>`);
    assert(roots.length == 1);
    assert(roots[0].children.length == 1);
    assert(roots[0].style == [Decl("display", "grid")]);
}

@("fixture.parseHtml.text")
unittest
{
    auto roots = parseHtml("<div id=a>\n  HH&#8203;HH &amp;\n  <div></div>x<!-- c --></div>");
    assert(roots[0].children.length == 3);
    assert(roots[0].children[0].text == "HH​HH &");
    assert(roots[0].children[2].text == "x");
}

// ---------------------------------------------------------------- HTML out

/// Renders `e` as HTML: the form the browsers lay out and `html` in a golden. `pretty`
/// indents nested elements, which adds whitespace text: only for trees where it lays out
/// as nothing (Taffy's, whose every container is flex or grid).
string renderHtml(ref const Element e, bool pretty = true)
{
    auto b = appender!string;
    void walk(ref const Element n, int depth)
    {
        b.put('<');
        b.put(n.tag);
        foreach (a; n.attrs)
        {
            b.put(' ');
            b.put(a.name);
            b.put(`="`);
            b.put(escapeAttr(a.value));
            b.put('"');
        }
        if (n.style.length)
        {
            b.put(` style="`);
            b.put(escapeAttr(n.style.map!(d => d.name ~ ": " ~ d.value ~ ";").join(" ")));
            b.put('"');
        }
        b.put('>');
        if (isVoid(n.tag))
            return;
        // Inline-level children lay out the whitespace around them: no indentation there.
        bool inlineKids = false;
        foreach (ref c; n.children)
            inlineKids = inlineKids || c.element !is null && c.element.styleOf("display").startsWith("inline");
        const indent = pretty && !inlineKids;
        bool nested = false;
        foreach (ref c; n.children)
        {
            if (c.element is null)
                b.put(escapeText(c.text));
            else
            {
                nested = indent;
                if (indent)
                {
                    b.put('\n');
                    foreach (_; 0 .. depth + 1)
                        b.put("  ");
                }
                walk(*c.element, depth + 1);
            }
        }
        if (nested)
        {
            b.put('\n');
            foreach (_; 0 .. depth)
                b.put("  ");
        }
        b.put("</");
        b.put(n.tag);
        b.put('>');
    }

    walk(e, 0);
    return b[];
}

private string escapeAttr(string s) @safe pure
{
    auto b = appender!string;
    foreach (ch; s)
        switch (ch)
        {
        case '&': b.put("&amp;"); break;
        case '"': b.put("&quot;"); break;
        case '<': b.put("&lt;"); break;
        default: b.put(ch);
        }
    return b[];
}

private string escapeText(string s) @safe pure
{
    auto b = appender!string;
    foreach (ch; s)
        switch (ch)
        {
        case '&': b.put("&amp;"); break;
        case '<': b.put("&lt;"); break;
        case '>': b.put("&gt;"); break;
        default: b.put(ch);
        }
    return b[];
}

@("fixture.renderHtml.roundTrip")
unittest
{
    const src = `<div id="test-root" style="display: grid; grid-template-areas: &quot;a&quot;;"><div>HH` ~ "​" ~ `H</div></div>`;
    auto r = parseHtml(src)[0];
    assert(renderHtml(*r) == "<div id=\"test-root\" style=\"display: grid; grid-template-areas: &quot;a&quot;;\">\n  <div>HH​H</div>\n</div>");
    assert(sameTree(*parseHtml(renderHtml(*r))[0], *r));
}

// ---------------------------------------------------------------- JSON

/// The fixture tree as JSON (`SCHEMA.md`, "fixture").
JSONValue toJson(ref const Element e)
{
    JSONValue j = JSONValue.emptyObject;
    if (e.tag != "div")
        j["tag"] = e.tag;
    if (e.attrs.length)
        j["attrs"] = JSONValue(e.attrs.map!(d => JSONValue([d.name, d.value])).array_);
    if (e.style.length)
        j["style"] = JSONValue(e.style.map!(d => JSONValue([d.name, d.value])).array_);
    if (e.pseudo.length)
        j["pseudo"] = JSONValue(e.pseudo.map!(p => JSONValue([JSONValue(p.selector),
            JSONValue(p.style.map!(d => JSONValue([d.name, d.value])).array_)])).array_);
    if (e.children.length)
    {
        JSONValue[] cs;
        foreach (ref c; e.children)
            cs ~= c.element is null ? JSONValue(c.text) : toJson(*c.element);
        j["children"] = JSONValue(cs);
    }
    return j;
}

/// Reads a fixture tree written by `toJson`.
Element* fromJson(in JSONValue j)
{
    auto e = new Element;
    if (auto t = "tag" in j.object)
        e.tag = t.str;
    if (auto a = "attrs" in j.object)
        foreach (p; a.array)
            e.attrs ~= Decl(p[0].str, p[1].str);
    if (auto s = "style" in j.object)
        foreach (p; s.array)
            e.style ~= Decl(p[0].str, p[1].str);
    if (auto ps = "pseudo" in j.object)
        foreach (p; ps.array)
        {
            Pseudo q = Pseudo(p[0].str);
            foreach (d; p[1].array)
                q.style ~= Decl(d[0].str, d[1].str);
            e.pseudo ~= q;
        }
    if (auto cs = "children" in j.object)
        foreach (c; cs.array)
            e.children ~= c.type == JSONType.string ? Child(null, c.str) : Child(fromJson(c), null);
    return e;
}

private JSONValue[] array_(R)(R r)
{
    JSONValue[] a;
    foreach (x; r)
        a ~= x;
    return a;
}

@("fixture.json.roundTrip")
unittest
{
    auto r = parseHtml(`<div id="test-root" style="display: grid"><div>HH</div><div style="width: 1px"></div></div>`)[0];
    assert(sameTree(*fromJson(toJson(*r)), *r));
}

/// Deep equality of two trees (`==` on `Element` compares child pointers).
bool sameTree(ref const Element a, ref const Element b) @safe pure nothrow
{
    if (a.tag != b.tag || a.attrs != b.attrs || a.style != b.style || a.children.length != b.children.length
        || a.pseudo != b.pseudo)
        return false;
    foreach (i, ref ca; a.children)
    {
        const cb = b.children[i];
        if ((ca.element is null) != (cb.element is null))
            return false;
        if (ca.element is null ? ca.text != cb.text : !sameTree(*ca.element, *cb.element))
            return false;
    }
    return true;
}

/// The body of a fixture's page: the root, inside its viewport wrapper if it has one.
/// A tree with pseudo-element rules gets them as a `<style>` first, each element named by its path from
/// `#test-root` (`:nth-child` counts element children, which are the tree's).
string renderBody(ref const Element root, const(Element)* viewport, bool pretty = true)
{
    const rules = pseudoStyle(root, viewport);
    if (viewport is null)
        return rules ~ renderHtml(root, pretty);
    Element v = Element(viewport.tag, viewport.attrs.dup, viewport.style.dup,
        [Child(() @trusted { return cast(Element*) &root; }(), null)]);
    return rules ~ renderHtml(v, pretty);
}

/// The `<style>` holding the pseudo-element rules of the tree and its viewport (`.viewport`), or "".
private string pseudoStyle(ref const Element root, const(Element)* viewport)
{
    import std.format : format;

    auto b = appender!string;
    void walk(ref const Element e, string path)
    {
        foreach (p; e.pseudo)
            b.put(format!"%s%s { %s }"(path, p.selector, p.style.map!(d => d.name ~ ": " ~ d.value ~ ";").join(" ")));
        size_t n;
        foreach (ref c; e.children)
            if (c.element !is null)
                walk(*c.element, format!"%s > :nth-child(%d)"(path, ++n));
    }

    if (viewport !is null)
        foreach (p; viewport.pseudo)
            b.put(format!".viewport%s { %s }"(p.selector, p.style.map!(d => d.name ~ ": " ~ d.value ~ ";").join(" ")));
    walk(root, "#test-root");
    if (b[].length == 0)
        return "";
    assert(root.attr("id") == "test-root", "pseudo-element rules need the root's id");
    return "<style>" ~ b[] ~ "</style>";
}

@("fixture.renderBody.pseudo")
unittest
{
    auto r = parseHtml(`<div id="test-root" style="display: grid"><div>a</div><div>b</div></div>`)[0];
    r.children[1].element.pseudo = [Pseudo("::first-letter", [Decl("line-height", "100px")])];
    assert(renderBody(*r, null, false) == `<style>#test-root > :nth-child(2)::first-letter { line-height: 100px; }</style>`
        ~ `<div id="test-root" style="display: grid;"><div>a</div><div>b</div></div>`);
    assert(sameTree(*fromJson(toJson(*r)), *r));
    auto v = parseHtml(`<div class="viewport" style="display: block"></div>`)[0];
    v.pseudo = [Pseudo("::first-line", [Decl("line-height", "200px")])];
    assert(renderBody(*r, v, false).startsWith(`<style>.viewport::first-line { line-height: 200px; }#test-root > `));
}
