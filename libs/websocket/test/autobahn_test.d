/**
The frames that the Autobahn test suite sent, replayed in every cut (WSP3). The
suite judged the run in which they were recorded, so the events are right as far as
it can tell. `libs/websocket/tools/autobahn.d` repeats the run.
*/
module autobahn_test;

import std.algorithm : findSplit, map;
import std.array : array, join;
import std.conv : text;
import std.string : lineSplitter;

import engine_test : engineOf, eventsOf;
import sparkles.websocket;

@safe:

private ubyte[] fromHex(const(char)[] digits) pure
{
    static uint valueOf(char c) pure => c <= '9' ? c - '0' : c - 'a' + 10;
    auto bytes = new ubyte[](digits.length / 2);
    foreach (i, ref b; bytes)
        b = cast(ubyte)(valueOf(digits[2 * i]) << 4 | valueOf(digits[2 * i + 1]));
    return bytes;
}

private string readable(string events) pure
{
    import std.format : format;
    import std.utf : byChar;

    return events.byChar.map!(c => c >= ' ' && c <= '~' ? text(c) : format!`\x%02x`(cast(ubyte) c)).join;
}

@("autobahn.replay")
unittest
{
    static immutable file = import("autobahn.txt");
    uint cases;
    auto lines = file.lineSplitter.array;
    foreach (i, line; lines)
    {
        if (line.length == 0 || line[0] == '#' || i && lines[i - 1].length)
            continue;
        ++cases;
        const parts = line.findSplit(" ");
        const bytes = fromHex(parts[2]);
        string events(size_t every, size_t cut) @safe
        {
            auto engine = engineOf!(WsRole.client);
            return readable(eventsOf(engine, bytes, every, cut));
        }

        const expected = lines[i + 1];
        const whole = events(size_t.max, 0);
        assert(whole == expected, text(parts[0], ": ", whole));
        assert(events(1, 0) == expected, text(parts[0], ", by single bytes"));
        foreach (cut; 1 .. bytes.length)
            assert(events(size_t.max, cut) == expected, text(parts[0], ", cut at ", cut));
    }
    assert(cases == 239, text(cases));
}
