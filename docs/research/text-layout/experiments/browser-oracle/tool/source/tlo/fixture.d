/**
 * The fixtures (`../fixtures.jsonl`) and the measure both sides report a line
 * break in: the number of visible code points before the line's start.
 */
module tlo.fixture;

import std.algorithm : filter, map;
import std.array : array;
import std.file : readText;
import std.json : JSONValue, parseJSON;
import std.utf : byDchar;

/**
 * A run of a fixture's text, padded as an inline element is: `padding` pixels
 * of `padding-inline-start` with `box-decoration-break: clone` in the
 * browsers, the item's `extraWidth` in text-layout (each charges it on every
 * line the run reaches).
 */
struct Item
{
    string text;
    double padding = 0;
}

/// One paragraph, laid out at each of `widths`.
struct Fixture
{
    string name, group, lang, primary, text;
    bool preWrap, keepAll;
    double[] widths;
    /// The paragraph as inline items (`prepareInline`), when it has any; `text` is their concatenation.
    Item[] items;
}

/// The fixtures of `path`: JSON Lines, a header (schema, note, default widths), then one fixture a line.
Fixture[] loadFixtures(string path)
{
    import std.string : lineSplitter;

    auto lines = readText(path).lineSplitter.filter!(l => l.length).array;
    auto head = parseJSON(lines[0]);
    if (head["schema"].str != "sparkles.text-layout-browser-oracle.fixtures/2")
        throw new Exception(path ~ ": unknown schema " ~ head["schema"].str);
    const defaults = head["defaultWidths"].array.map!num.array;
    Fixture[] r;
    foreach (line; lines[1 .. $])
    {
        auto f = parseJSON(line);
        Fixture x;
        x.name = f["name"].str;
        x.group = f["group"].str;
        x.lang = f["lang"].str;
        x.primary = f["primary"].str;
        if ("items" in f.object)
            foreach (it; f["items"].array)
            {
                x.items ~= Item(it["text"].str, "padding" in it.object ? num(it["padding"]) : 0);
                x.text ~= it["text"].str;
            }
        else
            x.text = f["text"].str;
        x.preWrap = "whiteSpace" in f.object && f["whiteSpace"].str == "preWrap";
        x.keepAll = "wordBreak" in f.object && f["wordBreak"].str == "keepAll";
        x.widths = "widths" in f.object ? f["widths"].array.map!num.array : defaults.dup;
        r ~= x;
    }
    return r;
}

/// A JSON number as a double.
double num(in JSONValue v)
{
    import std.json : JSONType;

    final switch (v.type)
    {
    case JSONType.integer: return v.integer;
    case JSONType.uinteger: return v.uinteger;
    case JSONType.float_: return v.floating;
    case JSONType.null_, JSONType.string, JSONType.object, JSONType.array, JSONType.true_, JSONType.false_:
        throw new Exception("not a number: " ~ v.toString);
    }
}

/**
 * Whether `c` is counted when a break position is located. Spaces, tabs,
 * newlines, U+200B and U+00AD are not: where they go at a break (hanging,
 * collapsed, shown as a hyphen) differs by engine without moving the break.
 */
bool visible(dchar c) @safe pure nothrow @nogc
    => !(c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '​' || c == '­');

/// The visible code points of `s`.
size_t visibleCount(in char[] s) @safe pure
{
    size_t n;
    foreach (dchar c; s.byDchar)
        if (visible(c))
            ++n;
    return n;
}

/// The visible code points of `s`, as a string (to quote around a break).
dstring visibleText(in char[] s) @safe pure
{
    dstring r;
    foreach (dchar c; s.byDchar)
        if (visible(c))
            r ~= c;
    return r;
}
