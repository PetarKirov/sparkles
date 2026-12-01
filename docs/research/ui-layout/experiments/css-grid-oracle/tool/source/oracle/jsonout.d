/**
 * Canonical JSON for goldens: one line per value, object keys sorted, ASCII
 * only (`\uXXXX` beyond it), integral numbers as integers and the rest with
 * at most six decimals. The same records always print the same bytes, so a
 * regeneration diffs only where something changed.
 */
module oracle.jsonout;

import std.algorithm : sort;
import std.array : appender, Appender;
import std.format : format;
import std.json : JSONType, JSONValue;
import std.math : isFinite, round;

/// `v` on one line, canonically.
string canonical(in JSONValue v)
{
    auto b = appender!string;
    put(b, v);
    return b[];
}

/// A number as goldens print it: an integer when it is one, else six decimals, trimmed.
string formatNumber(double d)
{
    if (!isFinite(d))
        return "null";
    if (d == round(d) && d > -1e15 && d < 1e15)
        return format!"%d"(cast(long) d);
    auto s = format!"%.6f"(d);
    size_t n = s.length;
    while (n > 0 && s[n - 1] == '0')
        n--;
    if (n > 0 && s[n - 1] == '.')
        n--;
    s = s[0 .. n];
    return s == "-0" ? "0" : s;
}

private void put(ref Appender!string b, in JSONValue v)
{
    final switch (v.type)
    {
    case JSONType.null_:
        b.put("null");
        break;
    case JSONType.true_:
        b.put("true");
        break;
    case JSONType.false_:
        b.put("false");
        break;
    case JSONType.integer:
        b.put(format!"%d"(v.integer));
        break;
    case JSONType.uinteger:
        b.put(format!"%d"(v.uinteger));
        break;
    case JSONType.float_:
        b.put(formatNumber(v.floating));
        break;
    case JSONType.string:
        putString(b, v.str);
        break;
    case JSONType.array:
        b.put('[');
        foreach (i, e; v.array)
        {
            if (i)
                b.put(", ");
            put(b, e);
        }
        b.put(']');
        break;
    case JSONType.object:
        auto keys = v.object.keys;
        sort(keys);
        b.put('{');
        foreach (i, k; keys)
        {
            if (i)
                b.put(", ");
            putString(b, k);
            b.put(": ");
            put(b, v.object[k]);
        }
        b.put('}');
        break;
    }
}

private void putString(ref Appender!string b, string s)
{
    b.put('"');
    foreach (dchar c; s)
    {
        switch (c)
        {
        case '"': b.put(`\"`); break;
        case '\\': b.put(`\\`); break;
        case '\n': b.put(`\n`); break;
        case '\r': b.put(`\r`); break;
        case '\t': b.put(`\t`); break;
        default:
            if (c < 0x20 || c > 0x7e)
            {
                if (c > 0xFFFF)
                {
                    const u = c - 0x10000;
                    b.put(format!`\u%04x\u%04x`(0xD800 + (u >> 10), 0xDC00 + (u & 0x3FF)));
                }
                else
                    b.put(format!`\u%04x`(cast(uint) c));
            }
            else
                b.put(cast(char) c);
        }
    }
    b.put('"');
}

@("jsonout.canonical")
unittest
{
    import std.json : parseJSON;

    assert(canonical(parseJSON(`{"b": [1.0, 0.5, 33.33333349227905], "a": "H​H"}`))
        == `{"a": "H\u200bH", "b": [1, 0.5, 33.333333]}`);
    assert(formatNumber(-0.0000001) == "0");
}
