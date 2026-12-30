/**
Word lists for the scripts written without spaces between words: UAX #14's
class SA (Thai, Lao, Khmer, Myanmar and their kin), whose line breaks fall
between words only a dictionary knows.

A word list is data a caller hands in, in the format `compileWordList`
(`sparkles.text_layout.language_compiler`) writes ahead of time; nothing
here picks a language, reads a file or holds a default. `TextEngine.openWordList`
opens one, and `PrepareOptions.words` names it for a paragraph.

The format, `WRD1`: the four ASCII bytes; a little-endian u32 format revision;
four strings, each a u32 byte length and UTF-8 (the list's name, its source
licence, the generator's revision, and the lowercase SHA-256 of the payload);
two u32 counts (edges, and the scalars of the longest word); then the payload,
eight bytes an edge. The edges are a minimal acyclic automaton: a state is a
run of edges sorted by scalar, the first run the root. An edge's first u32
holds its scalar (bits 0 to 20), whether it ends its state's run (bit 30) and
whether a word ends with it (bit 31); its second is the index of the run it
leads to, or 0 when no word goes on. Every run follows the edges leading to
it, so a walk always ends.
*/
module sparkles.text_layout.word_list;

import std.digest.sha : SHA256;

import sparkles.base.text.grapheme : GraphemeBreakState;
import sparkles.base.text.unicode_algorithm : UnicodeBoundary, UnicodeBoundaryKind;
import sparkles.base.text.unicode_tables : LineBreakClass, lineBreakClass;
import sparkles.base.text.utf : decodeToken, isUnicodeScalar, UtfMode, UtfStatus, UtfToken, UtfTokenKind;

import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.run_cache : Vec;

/// The format revision this reads and `compileWordList` writes.
enum uint wordListFormatRevision = 1;

/// Bits of an edge's first word.
package enum uint wordEdgeScalar = 0x1F_FFFF, wordEdgeLast = 1u << 30, wordEdgeAccepts = 1u << 31;

/// An open word list: views into the bytes it was opened from.
struct WordList
{
    /// What the list says it is, and what it was made from and by.
    const(char)[] name, sourceLicense, generatorRevision;
    /// The SHA-256 of its payload, in lowercase hexadecimal: its version.
    const(char)[] contentHash;
    /// The scalars of its longest word, as the list says: nothing here relies on it.
    uint longest;
    private const(ubyte)[] edges_;

@safe pure nothrow @nogc:

    /// How many edges its automaton holds.
    size_t edgeCount() const => edges_.length / 8;

    // Follows `scalar` from the run at edge `at`: whether some word goes that
    // way; if so `at` is the next run (0: none), `accepts` whether one ends.
    private bool step(ref uint at, dchar scalar, out bool accepts) const
    {
        for (size_t i = at;; ++i)
        {
            const word = number(edges_, i * 8);
            const s = word & wordEdgeScalar;
            if (s == scalar)
            {
                accepts = (word & wordEdgeAccepts) != 0;
                at = number(edges_, i * 8 + 4);
                return true;
            }
            if (s > scalar || word & wordEdgeLast)
                return false;
        }
    }

    /// Whether the list holds `word`.
    bool contains(scope const(dchar)[] word) const
    {
        uint at;
        bool accepts;
        foreach (i, c; word)
            if (i && at == 0 || !step(at, c, accepts))
                return false;
        return accepts;
    }
}

private uint number(scope const(ubyte)[] b, size_t at) @safe pure nothrow @nogc
    => b[at] | uint(b[at + 1]) << 8 | uint(b[at + 2]) << 16 | uint(b[at + 3]) << 24;

private bool validUtf8(scope const(char)[] s) @safe pure nothrow @nogc
{
    while (s.length)
    {
        const d = decodeToken(s, UtfMode.strict);
        if (d.result.status != UtfStatus.ok)
            return false;
        s = s[d.token.end - d.token.start .. $];
    }
    return true;
}

/**
Opens the word list `encoded` holds, borrowing its bytes. The whole of it is
checked first: its hash, that every state's edges are sorted and end, and
that every edge leads forwards, so no list of any content reads out of
bounds or loops. A failure is `LayoutErrorKind.invalidLanguageData`, `at`
the byte it was found at.
*/
LayoutResult!WordList openWordList(return const(ubyte)[] encoded) @safe pure nothrow @nogc
{
    static LayoutResult!WordList bad(size_t at) => layoutErr!WordList(LayoutErrorKind.invalidLanguageData, at);
    if (encoded.length < 8 || encoded[0 .. 4] != cast(const(ubyte)[]) "WRD1")
        return bad(0);
    if (number(encoded, 4) != wordListFormatRevision)
        return bad(4);
    size_t at = 8;
    const(char)[][4] strings;
    foreach (ref s; strings)
    {
        if (encoded.length - at < 4)
            return bad(at);
        const n = number(encoded, at);
        if (encoded.length - at - 4 < n)
            return bad(at);
        s = cast(const(char)[]) encoded[at + 4 .. at + 4 + n];
        if (!validUtf8(s))
            return bad(at + 4);
        at += 4 + n;
    }
    if (encoded.length - at < 8)
        return bad(at);
    const count = number(encoded, at), longest = number(encoded, at + 4);
    at += 8;
    const edges = encoded[at .. $];
    if (count == 0 || longest == 0 || edges.length / 8 != count || edges.length % 8)
        return bad(at);
    SHA256 hash;
    hash.put(edges);
    const digest = hash.finish();
    enum hex = "0123456789abcdef";
    if (strings[3].length != 64)
        return bad(8);
    foreach (i, b; digest)
        if (strings[3][2 * i] != hex[b >> 4] || strings[3][2 * i + 1] != hex[b & 15])
            return bad(8);
    // An edge leads to a run's first edge: one after an edge that ends a run.
    uint previous;
    bool first = true;
    foreach (size_t i; 0 .. count)
    {
        const word = number(edges, i * 8), target = number(edges, i * 8 + 4);
        const s = word & wordEdgeScalar;
        if (word & ~(wordEdgeScalar | wordEdgeLast | wordEdgeAccepts) || !isUnicodeScalar(s) || !first && s <= previous
            || target != 0 && (target <= i || target >= count || !(number(edges, (size_t(target) - 1) * 8) & wordEdgeLast))
            || target == 0 && !(word & wordEdgeAccepts))
            return bad(at + i * 8);
        previous = s;
        first = (word & wordEdgeLast) != 0;
    }
    if (!first)
        return bad(encoded.length);
    WordList list;
    list.name = strings[0];
    list.sourceLicense = strings[1];
    list.generatorRevision = strings[2];
    list.contentHash = strings[3];
    list.longest = longest;
    list.edges_ = edges;
    return layoutOk(list);
}

/// Scratch for `breakWords`, reused across paragraphs.
package struct WordScratch
{
    // The best way to divide the run from each scalar on: how many scalars
    // it leaves in no word (high half) and how many words it takes (low).
    Vec!ulong cost;
    // The scalars of the step taken there: a word's, or 0, one in no word.
    Vec!uint step;
    // Whether a word may start at each scalar.
    Vec!bool mayStart;
}

/**
Offers a break between the words of every run of class SA in `tokens`:
`bounds[k]`, prohibited by the untailored algorithm, becomes allowed where
one ends and another starts. Nothing else changes, and a break never falls
inside a grapheme cluster.

A run is divided so that the fewest scalars are left in no word, and then
into the fewest words; between equals, the one whose first word is longest.
Scalars in no word (a name, a loan) stay together, with a break between them
and the words around. It takes time linear in the run, times the longest
word at worst.
*/
package void breakWords(ref const WordList list, scope const(UtfToken)[] tokens, scope UnicodeBoundary[] bounds,
    ref WordScratch s) @safe pure nothrow @nogc
{
    size_t a;
    while (a < tokens.length)
    {
        if (!unspaced(tokens[a]))
        {
            ++a;
            continue;
        }
        size_t b = a + 1;
        while (b < tokens.length && unspaced(tokens[b]) && bounds[b].kind == UnicodeBoundaryKind.prohibited)
            ++b;
        breakRun(list, tokens[a .. b], bounds[a .. b], s);
        a = b;
    }
}

private bool unspaced(in UtfToken t) @safe pure nothrow @nogc
    => t.scalar >= 0xE00 && t.kind == UtfTokenKind.scalar && lineBreakClass(t.scalar) == LineBreakClass.SA;

private void breakRun(ref const WordList list, scope const(UtfToken)[] run, scope UnicodeBoundary[] bounds,
    ref WordScratch s) @safe pure nothrow @nogc
{
    const n = run.length;
    if (n < 2)
        return;
    s.cost.length = n + 1;
    s.step.length = n + 1;
    s.mayStart.length = n + 1;
    auto cost = s.cost[], step = s.step[], mayStart = s.mayStart[];
    GraphemeBreakState graphemes;
    foreach (k, ref t; run)
        mayStart[k] = graphemes.push(t.scalar) && (k == 0 || startsWord(run, k)) || k == 0;
    mayStart[n] = true;
    cost[n] = 0;
    step[n] = 0;
    foreach_reverse (i; 0 .. n)
    {
        cost[i] = cost[i + 1] + (1UL << 32);
        step[i] = 0;
        if (!mayStart[i])
            continue;
        uint at;
        bool accepts;
        foreach (j; i .. n)
        {
            if (!list.step(at, run[j].scalar, accepts))
                break;
            // A word of one scalar says little (a list holds many a lone
            // letter): it counts as in no word.
            if (accepts && j > i && mayStart[j + 1] && cost[j + 1] + 1 <= cost[i])
            {
                cost[i] = cost[j + 1] + 1;
                step[i] = cast(uint) (j + 1 - i);
            }
            if (at == 0)
                break;
        }
    }
    for (size_t i = 0; i < n;)
    {
        const word = step[i];
        if (i && (word || step[i - 1]))
            bounds[i].kind = UnicodeBoundaryKind.allowed;
        // `step[i - 1]` above reads the step that ended here: a word leaves
        // its length at its last scalar too.
        const next = i + (word ? word : 1);
        step[next - 1] = word;
        i = next;
    }
}

/*
Whether a word can start at `run[k]`, whatever the list says, so text it does
not know breaks no worse than it must: not after a vowel written before its
consonant, nor before one that needs a consonant, a repetition or
abbreviation mark, or a Myanmar consonant that closes the syllable before it.
*/
private bool startsWord(scope const(UtfToken)[] run, size_t k) @safe pure nothrow @nogc
{
    const l = run[k - 1].scalar, r = run[k].scalar;
    if (l >= 0xE40 && l <= 0xE44 || l >= 0xEC0 && l <= 0xEC4)
        return false;
    switch (r)
    {
    case 0xE2F, 0xE30, 0xE32, 0xE33, 0xE45, 0xE46: // ฯ ะ า ำ ๅ ๆ
    case 0xEAF, 0xEB0, 0xEB2, 0xEB3, 0xEBD, 0xEC6: // ຯ ະ າ ຳ ຽ ໆ
        return false;
    default:
    }
    if (r >= 0x1000 && r <= 0x1021)
        foreach (t; run[k + 1 .. $])
        {
            if (t.scalar == 0x103A || t.scalar == 0x1039) // asat, virama
                return false;
            if (t.scalar != 0x1037) // a tone may stand before the asat
                break;
        }
    return true;
}

version (unittest)
{
    import sparkles.text_layout.language_compiler : compileWordList, WordListSource;

    // `text` divided by `words`, '|' between; the test's own compiler and decoder run on the GC.
    private string divided(string[] words, string text) @safe pure
    {
        import sparkles.base.text.line_break : LineBreakWorkspaceEntry, lineOpportunities;
        import std.utf : byDchar, codeLength;

        const bytes = compileWordList(words, WordListSource("test", "CC0-1.0"));
        const list = openWordList(bytes).value;
        UtfToken[] tokens;
        size_t at;
        foreach (c; text.byDchar)
        {
            tokens ~= UtfToken(UtfTokenKind.scalar, c, 0, at, at + codeLength!char(c));
            at = tokens[$ - 1].end;
        }
        auto bounds = new UnicodeBoundary[tokens.length + 1];
        auto work = new LineBreakWorkspaceEntry[tokens.length];
        lineOpportunities(tokens, bounds, work);
        WordScratch s;
        breakWords(list, tokens, bounds, s);
        string r;
        foreach (k, ref t; tokens)
        {
            if (k && bounds[k].kind == UnicodeBoundaryKind.allowed)
                r ~= '|';
            r ~= text[t.start .. t.end];
        }
        return r;
    }
}

///
@("text_layout.word_list.breakWords.thai")
@safe pure unittest
{
    // "Thai language": two words written together.
    assert(divided(["ภาษา", "ไทย"], "ภาษาไทย") == "ภาษา|ไทย");
    // Fewest scalars in no word, then fewest words: the greedy longest word
    // first ("ตากล", leaving "ม" alone) is not taken.
    assert(divided(["ตา", "กลม", "ตากล"], "ตากลม") == "ตา|กลม");
    // Of two divisions as good, the one with the longer first word.
    assert(divided(["ตา", "ตาก", "กลม", "ลม"], "ตากลม") == "ตาก|ลม");
    // A name the list does not hold stays together between words it does.
    assert(divided(["ที่", "บ้าน"], "ที่สมชายบ้าน") == "ที่|สมชาย|บ้าน");
    // No break before a mark, a repetition mark or after a leading vowel.
    assert(divided(["เด็ก", "ดี"], "เด็กๆดี") == "เด็กๆ|ดี");
    assert(divided(["ดี"], "เดี") == "เดี");
}

@("text_layout.word_list.breakWords.otherText")
@safe pure unittest
{
    // Other scripts, spaces and characters that forbid a break are as they were.
    assert(divided(["ภาษา", "ไทย"], "Thai ภาษาไทย, ไทยabc") == "Thai |ภาษา|ไทย, |ไทยabc");
    assert(divided(["ภาษา", "ไทย"], "ภาษา\u2060ไทย") == "ภาษา\u2060ไทย");
    // Lao, Khmer and Myanmar, by the same rule.
    assert(divided(["ພາສາ", "ລາວ"], "ພາສາລາວ") == "ພາສາ|ລາວ");
    assert(divided(["ភាសា", "ខ្មែរ"], "ភាសាខ្មែរ") == "ភាសា|ខ្មែរ");
    assert(divided(["မြန်မာ", "ဘာသာ"], "မြန်မာဘာသာ") == "မြန်မာ|ဘာသာ");
}

@("text_layout.word_list.openWordList.contains")
@safe pure unittest
{
    const bytes = compileWordList(["กา", "กาก", "ตา", "ตาก", "ก"], WordListSource("birds", "CC0-1.0"));
    const list = openWordList(bytes).value;
    assert(list.name == "birds" && list.sourceLicense == "CC0-1.0" && list.longest == 3);
    foreach (w; ["กา"d, "กาก"d, "ตา"d, "ตาก"d, "ก"d])
        assert(list.contains(w));
    foreach (w; ["ต"d, "กากก"d, "า"d, ""d])
        assert(!list.contains(w));
    // Suffixes are shared: กา(ก) and ตา(ก) are one run each past their first letter.
    assert(list.edgeCount == 4);
}

@("text_layout.word_list.openWordList.rejects")
@safe pure unittest
{
    const bytes = compileWordList(["กา", "ตาก"], WordListSource("t", "CC0-1.0"));
    assert(openWordList(bytes).hasValue);
    // Any truncation, and any byte changed, is refused.
    foreach (n; 0 .. bytes.length)
        assert(openWordList(bytes[0 .. n]).error.kind == LayoutErrorKind.invalidLanguageData);
    foreach (i; 0 .. bytes.length)
    {
        auto changed = bytes.dup;
        changed[i] ^= 0x40;
        const r = openWordList(changed);
        // (The name, licence and generator are not hashed.)
        assert(r.hasError || r.value.edges_ == bytes[$ - r.value.edges_.length .. $]);
    }
}

@("text_layout.word_list.openWordList.rejectsLoops")
@safe pure unittest
{
    import sparkles.text_layout.language_compiler : encodeWordList;

    // One state whose edge leads to itself, and one that leads past the end,
    // each under a hash that matches.
    static immutable uint[2] self = [0xE01 | wordEdgeLast | wordEdgeAccepts, 0];
    assert(openWordList(encodeWordList([self], 1, WordListSource("t", "x"))).hasValue);
    static immutable uint[2][2] loop = [[0xE01 | wordEdgeLast, 1], [0xE02 | wordEdgeLast, 1]];
    assert(openWordList(encodeWordList(loop, 2, WordListSource("t", "x"))).hasError);
    static immutable uint[2] past = [0xE01 | wordEdgeLast, 7];
    assert(openWordList(encodeWordList([past], 1, WordListSource("t", "x"))).hasError);
    // An edge that is no scalar, and a name that is no text.
    const uint[2] surrogate = [0xD800 | wordEdgeLast | wordEdgeAccepts, 0];
    assert(openWordList(encodeWordList([surrogate], 1, WordListSource("t", "x"))).hasError);
    assert(openWordList(encodeWordList([self], 1, WordListSource("\xFF", "x"))).hasError);
}
