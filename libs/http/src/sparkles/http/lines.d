/// Collecting the lines of a head or of trailers as they arrive, and reading
/// fields from them (H1P1 and H1P2 of `docs/specs/http/http1.md`).
module sparkles.http.lines;

import sparkles.http.errors : HttpLimit;
import sparkles.http.fields : Fields, Span;
import sparkles.base.memory_source : SourcedArray;
import sparkles.http.syntax : findLineFeed, isBlank, isText, isToken;

@safe pure nothrow @nogc:

/// What ends the collecting, or what is wrong with a line.
package enum LineResult : ubyte
{
    more,        /// everything was taken, and the empty line has not come
    complete,    /// the empty line was taken
    bareFeed,    /// P2: a line ends without a carriage return
    emptyStart,  /// P1: an empty line in front
    noMemory,    ///
    tooLarge,    /// HL1 or HL17
    tooMany,     /// HL2 or HL17
}

/// How much is allowed, and how strictly lines end.
package struct LineRules
{
    uint maxBytes, maxFields;
    bool isStrict;       /// a line ends with CRLF; otherwise LF is enough
    ubyte skippedEmpty;  /// how many empty lines in front are skipped
    bool hasStartLine;   /// the first line is no field; otherwise an empty one ends all
}

/// What is known of the lines so far. It looks at each byte once.
package struct LineReader
{
@safe pure nothrow @nogc:
    uint lineStart; /// of the line that is not complete
    uint lines;     /// complete ones, without those that continue a field
    uint cost;      /// what counts against the limit
    private ubyte _skipped;
    size_t examined; /// bytes looked at to find the ends of lines (HX8)

    /// Takes bytes up to the empty line and adds them to `text`.
    LineResult take(ref SourcedArray!char text, scope const(ubyte)[] input, ref size_t used, in LineRules rules)
    {
        for (;;)
        {
            const rest = input[used .. $];
            const at = findLineFeed(rest);
            const found = at < rest.length;
            const taken = at + found;
            examined += taken;
            if (taken > rules.maxBytes - cost)
                return LineResult.tooLarge;
            if (!text.put(cast(const(char)[]) rest[0 .. taken]))
                return LineResult.noMemory;
            cost += cast(uint) taken;
            used += taken;
            if (!found)
                return LineResult.more;

            size_t end = text.length - 1;
            const hasReturn = end > lineStart && text[][end - 1] == '\r';
            if (!hasReturn && rules.isStrict)
                return LineResult.bareFeed;
            end -= hasReturn;
            if (end == lineStart)
            {
                if (lineStart != 0 || !rules.hasStartLine)
                    return LineResult.complete;
                if (_skipped++ == rules.skippedEmpty)
                    return LineResult.emptyStart;
                text.truncate(0);
                continue;
            }
            const isField = lineStart != 0 || !rules.hasStartLine;
            if (!isField || !isBlank(text[][lineStart]))
            {
                ++lines;
                if (lines - rules.hasStartLine > rules.maxFields && isField)
                    return LineResult.tooMany;
                if (isField)
                {
                    if (32 > rules.maxBytes - cost)
                        return LineResult.tooLarge;
                    cost += 32;
                }
            }
            lineStart = cast(uint) text.length;
        }
    }

    /// Begins another head of the same message, whose cost adds to that before.
    void next()
    {
        lineStart = lines = 0;
        _skipped = 0;
    }
}

/// The next line from `at` without its end, and `at` behind it. The text ends
/// with an empty line.
package Span nextLine(scope const(char)[] text, ref uint at)
{
    const from = at;
    const feed = cast(uint)(at + findLineFeed(cast(const(ubyte)[]) text[at .. $]));
    at = feed + 1;
    return Span(from, feed - from - (feed > from && text[feed - 1] == '\r'));
}

/**
Reads the field lines of `fields.text` from `at` to the empty line. A null result
is success. `foldedAllowed` joins a field on several lines with one space (P6).
*/
package string readFields(ref Fields fields, uint at, bool foldedAllowed, out bool noMemory)
{
    bool isFirst = true;
    for (;; isFirst = false)
    {
        const line = nextLine(fields.text[], at);
        if (line.length == 0)
            return null;
        auto text = line.of(fields.text[]);
        if (isBlank(text[0]))
        {
            if (isFirst)
                return "the first field line begins with a blank";
            if (!foldedAllowed)
                return "a field continues on the next line";
            uint skip;
            while (skip < text.length && isBlank(text[skip]))
                ++skip;
            uint length = cast(uint) text.length;
            while (length > skip && isBlank(text[length - 1]))
                --length;
            const more = text[skip .. length];
            if (!isText(more))
                return "a field's value has a control byte";
            if (more.length == 0)
                continue;
            // The line end and the blanks leave room for the space.
            const last = fields.lastValue;
            uint to = last.start + last.length;
            auto all = fields.text[];
            if (last.length != 0)
                all[to++] = ' ';
            foreach (i; 0 .. more.length)
                all[to + i] = all[line.start + skip + i];
            fields.extendLast(cast(uint)(to + more.length - last.start));
            continue;
        }

        uint colon;
        while (colon < text.length && text[colon] != ':')
            ++colon;
        if (colon == text.length)
            return "a field line has no colon";
        if (!isToken(text[0 .. colon]))
            return "a field's name is empty or has a byte that names cannot have";
        uint from = colon + 1, to = cast(uint) text.length;
        while (from < to && isBlank(text[from]))
            ++from;
        while (to > from && isBlank(text[to - 1]))
            --to;
        if (!isText(text[from .. to]))
            return "a field's value has a control byte";
        if (!fields.enter(Span(line.start, colon), Span(line.start + from, to - from)))
        {
            noMemory = true;
            return "no memory for the fields";
        }
    }
}

version (unittest) private string readAll(string text, bool folded, ref Fields fields)
{
    fields.clear();
    bool noMemory;
    assert(fields.text.put(text));
    return readFields(fields, 0, folded, noMemory);
}

/// P4 to P8: what a field line may be.
@("lines.readFields")
@safe pure nothrow @nogc unittest
{
    Fields fields;
    assert(readAll("A: 1\r\nB:2\r\nC:\t 3 \t\r\nD:\r\n\r\n", false, fields) is null);
    assert(fields.length == 4 && fields[1].value == "2" && fields[2].value == "3" && fields[3].value == "");
    foreach (bad; [" A: 1\r\n\r\n", "A : 1\r\n\r\n", "A\t: 1\r\n\r\n", ": 1\r\n\r\n", "A\r\n\r\n", "A: \0\r\n\r\n",
            "A: 1\r2\r\n\r\n", "A: 1\r\r\n\r\n", "A B: 1\r\n\r\n", "A: \x7f\r\n\r\n"])
        foreach (folded; [false, true])
            assert(readAll(bad, folded, fields) !is null, bad);
}

/// P6: the parts of a field on several lines are joined with one space.
@("lines.readFields.folded")
@safe pure nothrow @nogc unittest
{
    Fields fields;
    enum text = "A: 1\r\n  2\t\r\n\t 3\nB: 4\r\n \r\n 5\r\nC:\r\n 6\r\n\r\n";
    assert(readAll(text, false, fields) !is null);
    assert(readAll(text, true, fields) is null);
    assert(fields.length == 3);
    assert(fields[0].value == "1 2 3" && fields[1].value == "4 5" && fields[2].value == "6");
    assert(fields[1].name == "B");
}
