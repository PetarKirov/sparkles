/**
The vendored vectors (oracle O1 of `docs/specs/http/testing.md`).

Each case in `vectors/*.txt` has the bytes, what the project that wrote it expects,
and what this library reports. Where the two disagree, `why` names the requirement.
*/
module vectors_test;

import std.algorithm.iteration : splitter;
import std.algorithm.searching : canFind, startsWith;
import std.string : lineSplitter, strip;

import sparkles.http : Role;
import transcript;

@safe:

private struct Case
{
    string name, role, bytes, theirs, ours, why;

    string run(Cuts cuts) const
    {
        const input = cast(immutable(ubyte)[]) unescaped(bytes);
        return role == "server" ? transcriptOf!(Role.server)(input, cuts) : transcriptOf!(Role.client)(input, cuts);
    }

    size_t length() const => unescaped(bytes).length;
}

private Case[] casesOf(string file)
{
    Case[] all;
    foreach (line; file.lineSplitter)
    {
        if (line.startsWith("["))
            all ~= Case(line[1 .. $ - 1]);
        static foreach (i, name; ["role", "bytes", "theirs", "ours", "why"])
            if (line.startsWith(name ~ " "))
                all[$ - 1].tupleof[i + 1] = line[name.length .. $].strip(" ");
    }
    return all;
}

private immutable string[2] files = [import("llhttp.txt"), import("http-desync-guardian.txt")];

/// Every case gives what its file says.
@("http1.vectors.whole")
unittest
{
    import std.conv : text;

    string wrong;
    foreach (file; files)
        foreach (one; casesOf(file))
        {
            const got = one.run(Cuts.init);
            if (got != one.ours)
                wrong ~= text("[", one.name, "]\nours   ", got, "\n");
        }
    assert(wrong.length == 0, wrong);
}

/// A case in which the other project refuses what this one accepts, or the other
/// way round, says why.
@("http1.vectors.differencesExplained")
unittest
{
    size_t n;
    foreach (file; files)
        foreach (one; casesOf(file))
        {
            ++n;
            const theyRefuse = one.theirs.canFind("then: ") || one.theirs.startsWith("Severe")
                || one.theirs.startsWith("Ambiguous");
            const weRefuse = one.ours.canFind("refused") || one.ours.canFind("; closed");
            assert((theyRefuse == weRefuse) == (one.why.length == 0), one.name);
        }
    assert(n > 250);
}

/// HX8: how the bytes are split changes nothing.
@("http1.vectors.everySplit")
unittest
{
    foreach (file; files)
        foreach (one; casesOf(file))
        {
            assert(one.run(Cuts(every: 1)) == one.ours, one.name);
            foreach (at; 1 .. one.length)
                assert(one.run(Cuts(at: at)) == one.ours, one.name);
        }
}
