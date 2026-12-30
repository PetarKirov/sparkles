/**
HTML/XML text escaping for output-range writers, and its reverse.

$(LREF writeHtmlEscaped) is the five-entity escape every HTML-emitting writer
needs (markup renderers, SVG text, report generators);
$(LREF characterReference) reads any reference HTML knows, as Markdown does.
Follows the `writers.d` conventions: a template over any `char` output
range, attributes inferred, `@safe pure nothrow @nogc` with a `@nogc`
writer, unescaped stretches flushed as whole slices.
*/
module sparkles.base.text.html;

import std.range.primitives : put;

/**
Writes `s` to `w`, escaping the five HTML/XML special characters
(`&` `<` `>` `"` `'` → `&amp;` `&lt;` `&gt;` `&quot;` `&#39;`).

The output is safe for element content and for single- or double-quoted
attribute values. `&#39;` is used over `&apos;` for HTML4 compatibility.
*/
void writeHtmlEscaped(Writer)(ref Writer w, scope const(char)[] s)
{
    size_t flushed = 0;
    foreach (i, char c; s)
    {
        string entity;
        switch (c)
        {
            case '&': entity = "&amp;"; break;
            case '<': entity = "&lt;"; break;
            case '>': entity = "&gt;"; break;
            case '"': entity = "&quot;"; break;
            case '\'': entity = "&#39;"; break;
            default: continue;
        }
        if (flushed < i)
            put(w, s[flushed .. i]);
        put(w, entity);
        flushed = i + 1;
    }
    if (flushed < s.length)
        put(w, s[flushed .. $]);
}

///
@("text.html.writeHtmlEscaped")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;

    checkWriter!((ref w) => writeHtmlEscaped(w, `if (a < b && c > 'x') "quote"`))(
        "if (a &lt; b &amp;&amp; c &gt; &#39;x&#39;) &quot;quote&quot;");
}

@("text.html.writeHtmlEscaped.passthrough")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;

    // nothing to escape: the input is flushed as one slice
    checkWriter!((ref w) => writeHtmlEscaped(w, "plain text 123"))("plain text 123");
    checkWriter!((ref w) => writeHtmlEscaped(w, ""))("");
}

@("text.html.writeHtmlEscaped.edges")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.buffer : checkWriter;

    checkWriter!((ref w) => writeHtmlEscaped(w, "&"))("&amp;");
    checkWriter!((ref w) => writeHtmlEscaped(w, "&&"))("&amp;&amp;");
    checkWriter!((ref w) => writeHtmlEscaped(w, "a&"))("a&amp;");
    checkWriter!((ref w) => writeHtmlEscaped(w, "&a"))("&amp;a");
    // UTF-8 multibyte content passes through untouched
    checkWriter!((ref w) => writeHtmlEscaped(w, "héllo <wörld>"))("héllo &lt;wörld&gt;");
}

/// What the characters `&…;` stand for: see $(LREF characterReference).
struct CharacterReference
{
    /// Its bytes, `&` and `;` included; 0 when the text starts with none.
    size_t length;
    /// The characters: one, or two for a few names.
    dchar[2] chars = 0;
    /// How many.
    ubyte count;
}

/**
Reads the character reference `s` starts with: a name of HTML's list
(`&nbsp;`), a decimal number (`&#160;`) or a hexadecimal one (`&#xA0;`), as
CommonMark §2.5 reads them. The `;` is required, names keep their case, and a
number that is no character, or 0, is U+FFFD. Its `length` is 0 when `s`
starts with none, for such text stands for itself.
*/
CharacterReference characterReference(scope const(char)[] s) @safe pure nothrow @nogc
{
    import sparkles.base.text.html_entities : htmlEntities;

    static CharacterReference one(size_t length, dchar c) => CharacterReference(length, [c, 0], 1);

    if (s.length < 3 || s[0] != '&')
        return CharacterReference.init;
    if (s[1] == '#')
    {
        const hex = s[2] == 'x' || s[2] == 'X';
        const from = hex ? 3 : 2, most = hex ? 6 : 7;
        uint value;
        size_t i = from;
        for (; i < s.length && i - from <= most; ++i)
        {
            const c = s[i], low = c | 0x20;
            const digit = c >= '0' && c <= '9' ? c - '0' : hex && low >= 'a' && low <= 'f' ? low - 'a' + 10 : -1;
            if (digit < 0)
                break;
            value = value * (hex ? 16 : 10) + digit;
        }
        if (i == from || i - from > most || i >= s.length || s[i] != ';')
            return CharacterReference.init;
        const valid = value && value < 0x11_0000 && !(value >= 0xD800 && value < 0xE000);
        return one(i + 1, valid ? cast(dchar) value : '\uFFFD');
    }
    size_t end = 1;
    while (end < s.length && (s[end] >= '0' && s[end] <= '9' || (s[end] | 0x20) >= 'a' && (s[end] | 0x20) <= 'z'))
        ++end;
    if (end >= s.length || s[end] != ';')
        return CharacterReference.init;
    const name = s[1 .. end];
    size_t low, high = htmlEntities.length;
    while (low < high)
    {
        const middle = (low + high) / 2;
        const e = &htmlEntities[middle];
        if (e.name == name)
            return CharacterReference(end + 1, [e.first, e.second], e.second ? 2 : 1);
        if (e.name < name)
            low = middle + 1;
        else
            high = middle;
    }
    return CharacterReference.init;
}

///
@("text.html.characterReference")
@safe pure nothrow @nogc
unittest
{
    static CharacterReference one(size_t length, dchar c) => CharacterReference(length, [c, 0], 1);

    assert(characterReference("&nbsp;words") == one(6, '\u00A0'));
    assert(characterReference("&#160;") == one(6, '\u00A0') && characterReference("&#xa0;") == one(6, '\u00A0'));
    assert(characterReference("&AElig;") == one(7, 'Æ') && characterReference("&aelig;") == one(7, 'æ'));
    assert(characterReference("&ngE;") == CharacterReference(5, ['\u2267', '\u0338'], 2));
    assert(characterReference("&#0;") == one(4, '\uFFFD') && characterReference("&#xD800;") == one(8, '\uFFFD'));
    // Text that only looks like one.
    static immutable plain = ["", "&", "&;", "&nbsp", "&nosuch;", "&#;", "&#x;", "&#12345678;", "&#x1234567;", "&#12", "a&lt;"];
    foreach (s; plain)
        assert(characterReference(s).length == 0, s);
}

@("text.html.characterReference.everyName")
@safe pure nothrow @nogc
unittest
{
    import sparkles.base.text.html_entities : htmlEntities;

    assert(htmlEntities.length == 2125);
    foreach (i, ref e; htmlEntities)
    {
        assert(!i || htmlEntities[i - 1].name < e.name);
        char[40] text = void;
        text[0] = '&';
        text[1 .. e.name.length + 1] = e.name;
        text[e.name.length + 1] = ';';
        assert(characterReference(text[0 .. e.name.length + 2])
            == CharacterReference(e.name.length + 2, [e.first, e.second], e.second ? 2 : 1));
    }
}
