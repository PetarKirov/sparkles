/**
Compiles language data ahead of time: hyphenation patterns to base's `HYP1`
(`sparkles.base.text.hyphenation`), and word lists to `WRD1`
(`sparkles.text_layout.word_list`). Pure functions on the GC, for a build
step, a tool or a program's start: preparation reads only what they write.

The command is `libs/text-layout/examples/compile-language-data.d`.
*/
module sparkles.text_layout.language_compiler;

import std.algorithm : all, canFind, each, filter, map, max, sort, splitter, startsWith, uniq;
import std.array : appender, array, join, split;
import std.conv : to;
import std.digest : LetterCase, toHexString;
import std.digest.sha : sha256Of;
import std.exception : enforce;
import std.range : retro;
import std.string : indexOf, lineSplitter, representation, strip;

import sparkles.base.text.hyphenation : hyphenationFormatRevision, hyphenationWordEnd, hyphenationWordStart;
import sparkles.base.text.unicode_tables : LineBreakClass, lineBreakClass, unicodeVersion;

import sparkles.text_layout.word_list : wordEdgeAccepts, wordEdgeLast, wordListFormatRevision;

@safe pure:

/// What this compiler writes as the generator's revision.
enum languageCompilerRevision = "sparkles-text-layout-language-compiler-1";

/// Hyphenation patterns in their source form (TeX's: Liang's algorithm).
struct PatternSource
{
    /// Patterns (`.ach4`, `4ab.`, `1ba`), and whole words with their only
    /// breaks marked (`ta-ble`, `present`), which replace what patterns say.
    string[] patterns, exceptions;
    /// The language's tag, and the licence the patterns are used under.
    string language, license;
}

/**
Reads a pattern file of the `hyph-utf8` project: TeX, of which this takes
`\patterns{…}` and `\hyphenation{…}`, comments left out. The tag is the
header's `tag:` when `language` is not given.
*/
PatternSource parseTexPatterns(string tex, string license, string language = null)
{
    PatternSource s;
    s.license = license;
    s.language = language;
    auto code = appender!string;
    foreach (line; tex.lineSplitter)
    {
        const at = line.indexOf('%');
        const comment = at < 0 ? "" : line[at + 1 .. $].strip;
        if (!s.language.length && comment.startsWith("tag:"))
            s.language = comment["tag:".length .. $].strip;
        code ~= at < 0 ? line : line[0 .. at];
        code ~= '\n';
    }
    string[] group(string command)
    {
        const at = code[].indexOf(command ~ "{");
        if (at < 0)
            return null;
        const rest = code[][at + command.length + 1 .. $];
        const end = rest.indexOf('}');
        enforce(end >= 0, command ~ " is not closed");
        return rest[0 .. end].split;
    }
    s.patterns = group(`\patterns`);
    s.exceptions = group(`\hyphenation`);
    enforce(s.patterns.length, `no \patterns{…}`);
    return s;
}

private struct PatternNode
{
    uint[dchar] next;
    ubyte[] weights;
}

private void put(ref ubyte[] to, uint n)
{
    foreach (shift; [0, 8, 16, 24])
        to ~= cast(ubyte) (n >> shift);
}

private void put(ref ubyte[] to, string s)
{
    to.put(s.length.to!uint);
    to ~= s.representation;
}

private string hashOfPayload(const(ubyte)[] payload)
    => sha256Of(payload).toHexString!(LetterCase.lower).idup;

/**
The `HYP1` resource of `source`: every pattern in one trie, every exception's
breaks taking a hyphen, `-`, before them. A pattern of weights and letters
only: a duplicate one, or anything TeX would refuse, throws. The same source
gives the same bytes.
*/
ubyte[] compileHyphenation(const PatternSource source)
{
    auto nodes = [PatternNode()];
    foreach (pattern; source.patterns)
    {
        const text = pattern.to!dstring;
        ubyte[] weights = [0];
        uint at;
        bool weighed; // the slot before the next letter has its digit
        foreach (i, c; text)
        {
            if (c >= '0' && c <= '9')
            {
                enforce(!weighed, "two weights together in " ~ pattern);
                weights[$ - 1] = cast(ubyte) (c - '0');
                weighed = true;
                continue;
            }
            enforce(c != '.' || i == 0 || i + 1 == text.length, "a word's edge inside " ~ pattern);
            const symbol = c != '.' ? cast(uint) c : i == 0 ? hyphenationWordStart : hyphenationWordEnd;
            if (auto next = symbol in nodes[at].next)
                at = *next;
            else
            {
                const made = nodes.length.to!uint;
                nodes[at].next[cast(dchar) symbol] = made;
                nodes ~= PatternNode();
                at = made;
            }
            weights ~= 0;
            weighed = false;
        }
        enforce(at != 0, "no letters in " ~ pattern);
        enforce(nodes[at].weights is null || nodes[at].weights == weights, "two weights for " ~ pattern);
        nodes[at].weights = weights;
    }

    ubyte[] nodeBytes, edgeBytes, weightBytes;
    uint edges;
    foreach (ref n; nodes)
    {
        nodeBytes.put(edges);
        nodeBytes.put(n.next.length.to!uint);
        nodeBytes.put(n.weights.length ? weightBytes.length.to!uint : 0);
        nodeBytes.put(n.weights.length.to!uint);
        auto symbols = n.next.keys;
        symbols.sort;
        foreach (c; symbols)
        {
            edgeBytes.put(cast(uint) c);
            edgeBytes.put(n.next[c]);
        }
        edges += symbols.length;
        weightBytes ~= n.weights;
    }

    ubyte[] keyBytes, exceptionBytes, breakBytes;
    uint keys, breaks, count;
    foreach (word; source.exceptions.dup.sort.uniq)
    {
        const parts = word.to!dstring.split('-');
        uint length;
        foreach (i, part; parts)
        {
            enforce(part.length, "an empty part in the exception " ~ word);
            if (i)
            {
                breakBytes.put(length);
                breakBytes.put(length);
                breakBytes.put(length);
                breakBytes.put("-");
                breakBytes.put("");
                breakBytes.put("");
            }
            foreach (c; part)
                keyBytes.put(cast(uint) c);
            length += part.length;
        }
        exceptionBytes.put(keys);
        exceptionBytes.put(length);
        exceptionBytes.put(breaks);
        exceptionBytes.put(parts.length.to!uint - 1);
        keys += length;
        breaks += parts.length - 1;
        ++count;
    }

    const payload = nodeBytes ~ edgeBytes ~ weightBytes ~ keyBytes ~ exceptionBytes ~ breakBytes;
    auto out_ = "HYP1".representation.dup;
    out_.put(hyphenationFormatRevision);
    out_.put(source.language);
    out_.put("liang-patterns");
    out_.put(unicodeVersion);
    out_.put(hashOfPayload(payload));
    out_.put(source.license);
    out_.put(languageCompilerRevision);
    out_.put(nodes.length.to!uint);
    out_.put(edges);
    out_.put(weightBytes.length.to!uint);
    out_.put(keys);
    out_.put(count);
    out_.put(breaks);
    return out_ ~ payload;
}

/// What a compiled word list says of itself.
struct WordListSource
{
    /// Its name and version, and the licence the words are used under.
    string name, license;
}

/**
Reads a word list as ICU keeps one: a word a line, anything after a tab (a
frequency) left out, `#` starting a comment line.
*/
string[] parseWordLines(string text)
{
    string[] words;
    foreach (line; text.lineSplitter)
    {
        if (line.startsWith("\uFEFF"))
            line = line["\uFEFF".length .. $];
        const tab = line.indexOf('\t');
        const word = line.strip;
        if (!word.length || word[0] == '#')
            continue;
        words ~= tab > 0 ? line[0 .. tab].strip : word;
    }
    return words;
}

/// The longest word a list may hold, in scalars.
enum maxWordScalars = 1024;

/**
The `WRD1` list of `words`, in any order: the smallest automaton that holds
them. A word some scalar of which is not of class SA (a space, a hyphen, a
Latin letter) is never met whole in a run, and is left out. The same words
give the same bytes. Throws when no word is left, or on a word of more than
`maxWordScalars`.
*/
ubyte[] compileWordList(const(string)[] words, const WordListSource source)
{
    auto sorted = words
        .map!(w => w.to!dstring)
        .filter!(w => w.length && !w.canFind!(c => lineBreakClass(c) != LineBreakClass.SA))
        .array
        .sort
        .uniq
        .array;
    enforce(sorted.length, "no word of class SA");
    enforce(sorted.all!(w => w.length <= maxWordScalars), "a word too long to be one");

    // States by their edges: equal ones are one state. 0 is the state no word
    // goes on from. A state's number is above every state it leads to.
    static struct Edge
    {
        uint word, state;
    }
    immutable(Edge)[][] states = [null];
    uint[immutable(Edge)[]] known;
    uint state(const(dstring)[] group, size_t depth)
    {
        immutable(Edge)[] edges;
        while (group.length)
        {
            const c = group[0][depth];
            size_t n = 1;
            while (n < group.length && group[n][depth] == c)
                ++n;
            const accepts = group[0].length == depth + 1;
            const longer = group[accepts .. n];
            edges ~= Edge(c | (accepts ? wordEdgeAccepts : 0), longer.length ? state(longer, depth + 1) : 0);
            group = group[n .. $];
        }
        edges = edges[0 .. $ - 1] ~ Edge(edges[$ - 1].word | wordEdgeLast, edges[$ - 1].state);
        if (auto same = edges in known)
            return *same;
        states ~= edges;
        return known[edges] = (states.length - 1).to!uint;
    }
    state(sorted, 0);

    // From the root, the last made, down: every state before those it leads to.
    auto first = new uint[states.length];
    uint at;
    foreach_reverse (i; 1 .. states.length)
    {
        first[i] = at;
        at += states[i].length;
    }
    uint[2][] edges;
    foreach (s; states[1 .. $].retro)
        foreach (e; s)
            edges ~= [e.word, first[e.state]];
    size_t longest;
    sorted.each!(w => longest = max(longest, w.length));
    return encodeWordList(edges, longest.to!uint, source);
}

// The bytes of a list whose edges are given (a test hands in ones no compiler writes).
package ubyte[] encodeWordList(const(uint[2])[] edges, uint longest, const WordListSource source)
{
    ubyte[] payload;
    foreach (e; edges)
    {
        payload.put(e[0]);
        payload.put(e[1]);
    }
    auto out_ = "WRD1".representation.dup;
    out_.put(wordListFormatRevision);
    out_.put(source.name);
    out_.put(source.license);
    out_.put(languageCompilerRevision);
    out_.put(hashOfPayload(payload));
    out_.put(edges.length.to!uint);
    out_.put(longest);
    return out_ ~ payload;
}

///
@("text_layout.language_compiler.parseTexPatterns")
unittest
{
    const s = parseTexPatterns("% tag: xx\n\\patterns{ % a note\n.a1b\nb2c. }\n\\hyphenation{\nta-ble\n}\n", "MIT");
    assert(s.language == "xx" && s.license == "MIT");
    assert(s.patterns == [".a1b", "b2c."] && s.exceptions == ["ta-ble"]);
}

@("text_layout.language_compiler.compileWordList.rejects")
@safe unittest
{
    import std.exception : assertThrown;
    import std.range : repeat;

    assertThrown(compileWordList(["abc"], WordListSource("t", "x")));
    assertThrown(compileWordList(["ก".repeat(100_000).join], WordListSource("t", "x")));
}

@("text_layout.language_compiler.compileHyphenation.rejects")
unittest
{
    import std.exception : assertThrown;

    foreach (bad; ["a12b", "a.b", "12", ""])
        assertThrown(compileHyphenation(PatternSource([bad], null, "xx", "MIT")));
    assertThrown(compileHyphenation(PatternSource(["a1b", "a2b"], null, "xx", "MIT")));
    assertThrown(compileHyphenation(PatternSource(["a1b"], ["a--b"], "xx", "MIT")));
}

///
@("text_layout.language_compiler.parseWordLines")
unittest
{
    assert(parseWordLines("\uFEFF # a comment\nกก\nกง\t25\r\n\n") == ["กก", "กง"]);
}
