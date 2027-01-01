/// UTF-8 that arrives in pieces (WSF3).
module sparkles.websocket.utf8;

import sparkles.base.text.utf8 : indexOfInvalidUtf8;

@safe pure nothrow @nogc:

/// What is known of a text so far.
package struct Utf8Reader
{
@safe pure nothrow @nogc:
    private ubyte _missing;  // bytes of the current character
    private ubyte _low, _high; // what the next one may be

    /// Whether the text ends between two characters.
    bool isComplete() const scope => _missing == 0;

    /// Reads a piece. The result is the index of the first byte that no UTF-8 text
    /// has there, or the length.
    size_t read(scope const(ubyte)[] piece) scope
    {
        size_t i;
        while (i < piece.length && _missing)
            if (!step(piece[i++]))
                return i - 1;
        // The rest begins with a character; of the last one only a part may be there.
        i += indexOfInvalidUtf8(cast(const(char)[]) piece[i .. $]);
        for (; i < piece.length; ++i)
            if (!step(piece[i]))
                return i;
        return i;
    }

    // The table 3-7 of the Unicode standard.
    private bool step(ubyte b) scope
    {
        if (_missing)
        {
            if (b < _low || b > _high)
                return false;
            --_missing;
            _low = 0x80;
            _high = 0xbf;
            return true;
        }
        if (b < 0x80)
            return true;
        if (b < 0xc2 || b > 0xf4)
            return false;
        _missing = b < 0xe0 ? 1 : b < 0xf0 ? 2 : 3;
        _low = b == 0xe0 ? 0xa0 : b == 0xf0 ? 0x90 : 0x80;
        _high = b == 0xed ? 0x9f : b == 0xf4 ? 0x8f : 0xbf;
        return true;
    }
}

/// The same answer for the whole and for every cut, and the same as from the
/// validator of whole texts.
@("utf8.Utf8Reader.everyCut")
@safe pure nothrow @nogc unittest
{
    static immutable string[] good = ["", "a", "\u00e4", "\u20ac", "\U0001F600", "a\u00e4\u20ac\U0001F600z",
        "\xf4\x8f\xbf\xbf", "\xed\x9f\xbf\xee\x80\x80", "0123456789\u20ac0123456789\u20ac"];
    foreach (text; good)
        foreach (cut; 0 .. text.length + 1)
            foreach (second; cut .. text.length + 1)
            {
                const bytes = cast(const(ubyte)[]) text;
                Utf8Reader reader;
                assert(reader.read(bytes[0 .. cut]) == cut && reader.read(bytes[cut .. second]) == second - cut);
                assert(reader.read(bytes[second .. $]) == text.length - second && reader.isComplete);
            }

    static struct Bad { string text; size_t at; }
    static immutable Bad[] bad = [Bad("\x80", 0), Bad("a\xc0\x80", 1), Bad("\xc1\xbf", 0), Bad("\xe0\x9f\xbf", 1),
        Bad("\xed\xa0\x80", 1), Bad("\xf0\x8f\xbf\xbf", 1), Bad("\xf4\x90\x80\x80", 1), Bad("\xf5", 0), Bad("\xff", 0),
        Bad("\u20ac\xe2\x82x", 5), Bad("\xe2(\xa1", 1), Bad("0123456789\xe2\x82\xe2", 12)];
    foreach (one; bad)
        foreach (cut; 0 .. one.at + 1)
        {
            const bytes = cast(const(ubyte)[]) one.text;
            Utf8Reader reader;
            assert(reader.read(bytes[0 .. cut]) == cut);
            assert(reader.read(bytes[cut .. $]) == one.at - cut);
        }

    Utf8Reader cutOff;
    assert(cutOff.read(cast(const(ubyte)[]) "\xf0\x9f\x98") == 3 && !cutOff.isComplete);
}
