/// The sets of bytes that HTTP's grammar is made of, and searches over them.
module sparkles.http.syntax;

@safe pure nothrow @nogc:

private bool[256] tokenBytes()
{
    bool[256] table;
    foreach (c; "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
        table[c] = true;
    return table;
}

private static immutable bool[256] isTokenByte = tokenBytes();

/// HM3: a `token` of RFC 9110 §5.6.2, which is never empty.
bool isToken(scope const(char)[] text)
{
    foreach (c; text)
        if (!isTokenByte[c])
            return false;
    return text.length != 0;
}

/// A byte of a field's value or of a reason: any but controls, and a tab.
package bool isTextByte(char c) => c >= ' ' && c != 0x7f || c == '\t';

/// ditto
package bool isText(scope const(char)[] text)
{
    size_t i;
    for (; i + 8 <= text.length; i += 8)
    {
        const x = eight(text, i);
        // Exact for the lowest hit, and a word without one has none.
        const low = (x - ones * 0x20) & ~x;
        const del = x ^ ones * 0x7f;
        if ((low | (del - ones) & ~del) & highs)
            foreach (c; text[i .. i + 8])
                if (!isTextByte(c))
                    return false;
    }
    foreach (c; text[i .. $])
        if (!isTextByte(c))
            return false;
    return true;
}

/// HM4: what a field may hold. No control byte but the tab, and neither begins
/// nor ends with a space or a tab.
bool isFieldValue(scope const(char)[] value)
    => value.length == 0 || !isBlank(value[0]) && !isBlank(value[$ - 1]) && isText(value);

package bool isBlank(char c) => c == ' ' || c == '\t';

package bool isDigit(char c) => c >= '0' && c <= '9';

package bool isHexDigit(char c) => isDigit(c) || (c | 0x20) >= 'a' && (c | 0x20) <= 'f';

package bool isAlpha(char c) => (c | 0x20) >= 'a' && (c | 0x20) <= 'z';

package char toLower(char c) => c >= 'A' && c <= 'Z' ? cast(char)(c | 0x20) : c;

/// Whether two texts are equal without regard to ASCII case.
bool equalsIgnoringCase(scope const(char)[] a, scope const(char)[] b)
{
    if (a.length != b.length)
        return false;
    foreach (i, c; a)
        if (c != b[i] && toLower(c) != toLower(b[i]))
            return false;
    return true;
}

package const(char)[] trimmed(return scope const(char)[] text)
{
    while (text.length && isBlank(text[0]))
        text = text[1 .. $];
    while (text.length && isBlank(text[$ - 1]))
        text = text[0 .. $ - 1];
    return text;
}

/// The elements of a list whose separator is a comma, each without the blanks
/// around it. An empty text has one element, which is empty.
package struct ListElements
{
@safe pure nothrow @nogc:
    private const(char)[] _rest;
    private bool _over;

    bool empty() const scope => _over;

    const(char)[] front() const return scope
    {
        foreach (i, c; _rest)
            if (c == ',')
                return trimmed(_rest[0 .. i]);
        return trimmed(_rest);
    }

    void popFront() scope
    {
        foreach (i, c; _rest)
            if (c == ',')
            {
                _rest = _rest[i + 1 .. $];
                return;
            }
        _over = true;
    }
}

private enum ulong ones = 0x0101_0101_0101_0101, highs = 0x8080_8080_8080_8080;

// Eight bytes as one number, the first one lowest. LDC makes one load of it.
private ulong eight(scope const(char)[] text, size_t i)
{
    ulong x;
    static foreach (k; 0 .. 8)
        x |= ulong(text[i + k]) << 8 * k;
    return x;
}

/// Where the first line feed is, or the length.
package size_t findLineFeed(scope const(ubyte)[] bytes)
{
    import core.bitop : bsf;

    const text = cast(const(char)[]) bytes;
    size_t i;
    for (; i + 8 <= text.length; i += 8)
    {
        const x = eight(text, i) ^ ones * '\n';
        const hits = (x - ones) & ~x & highs;
        if (hits)
            return i + bsf(hits) / 8;
    }
    for (; i < text.length; ++i)
        if (text[i] == '\n')
            break;
    return i;
}

/// The sets agree with the grammar for each byte, at each place in a word.
@("syntax.everyByte")
@safe pure nothrow @nogc unittest
{
    enum separators = "\"(),/:;<=>?@[\\]{}";
    foreach (uint n; 0 .. 256)
    {
        const c = cast(char) n;
        bool separator;
        foreach (s; separators)
            separator |= s == c;
        assert(isToken((() @trusted => (&c)[0 .. 1])()) == (n > 32 && n < 127 && !separator));
        foreach (at; 0 .. 19)
        {
            char[19] text = 'x';
            text[at] = c;
            assert(isText(text[]) == (n == 9 || n >= 32 && n != 127));
            assert(findLineFeed(cast(const(ubyte)[]) text[]) == (c == '\n' ? at : text.length));
            const edge = at == 0 || at == text.length - 1;
            assert(isFieldValue(text[]) == (isText(text[]) && !(edge && (n == 9 || n == 32))));
        }
    }
    assert(!isToken("") && isFieldValue(""));
    assert(equalsIgnoringCase("Content-Length", "content-lENGTH") && !equalsIgnoringCase("a-b", "a\rb"));
}

/// Empty elements are reported and not skipped.
@("syntax.ListElements")
@safe pure nothrow @nogc unittest
{
    static void check(string text, scope const(string)[] wanted...)
    {
        size_t n;
        foreach (element; ListElements(text))
            assert(n < wanted.length && element == wanted[n++]);
        assert(n == wanted.length);
    }

    check("a", "a");
    check(" a ,\tb", "a", "b");
    check("a,,b,", "a", "", "b", "");
    check("", "");
}
