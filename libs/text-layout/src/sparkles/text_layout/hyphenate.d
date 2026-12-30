/**
Automatic hyphenation: where a word may take a hyphen, from the patterns of
its language (`sparkles.base.text.hyphenation`, Liang's algorithm).

The patterns are data a caller hands in, compiled to `HYP1` ahead of time
(`compileHyphenation`); `TextEngine.openHyphenation` opens them, and
`PrepareOptions.hyphenation` or `InlineItem.hyphenation` names them. Nothing
here knows a language. A place a word may break is a `softHyphen` segment of
no bytes in the prepared paragraph: the text is never changed, and lines
break, measure and paint there as at a U+00AD.
*/
module sparkles.text_layout.hyphenate;

import sparkles.base.text.casing : unicodeSimpleLower;
import sparkles.base.text.grapheme : GraphemeBreakState;
import sparkles.base.text.hyphenation;
import sparkles.base.text.unicode_algorithm : UnicodeSourceSpan;
import sparkles.base.text.unicode_tables : GeneralCategory, generalCategory;
import sparkles.base.text.utf : encodeScalar, UtfToken, UtfTokenKind;

import sparkles.text_layout.errors : LayoutErrorKind, LayoutResult, layoutErr, layoutOk;
import sparkles.text_layout.run_cache : Vec;

/// The fewest grapheme clusters automatic hyphenation leaves on either side of a hyphen.
struct HyphenationMinima
{
    /// Before the hyphen, and after it. A pattern file states its language's
    /// (English: 2 and 3).
    ubyte left = 2, right = 3;
}

/// No word longer than this many scalars is hyphenated.
package enum maxHyphenatedWord = 255;

/// Opened patterns: the tables `HYP1` bytes decode to, and what they borrow.
package struct Hyphenator
{
    private Vec!HyphenationNode nodes_;
    private Vec!HyphenationEdge edges_;
    private Vec!ubyte weights_;
    private Vec!dchar keys_;
    private Vec!HyphenationException exceptions_;
    private Vec!HyphenationExceptionBreak breaks_;
    private HyphenationResource resource_;
    package const(ubyte)[] bytes;
    package HyphenationMinima minima;

    @disable this(this);

@safe nothrow @nogc:

    /// What the patterns are, and their version (`contentHash`).
    HyphenationIdentity identity() const pure return => resource_.tables.identity;

    /// Decodes `encoded`, which must outlive this; `at` a failure is base's `HyphenationStatus`.
    package LayoutResult!size_t open(const(ubyte)[] encoded, HyphenationMinima m)
    {
        // The counts come before the tables, after six strings: sized from
        // them, no parse is retried. The parser checks what they claim.
        uint[6] counts;
        if (!readCounts(encoded, counts))
            return layoutErr!size_t(LayoutErrorKind.invalidLanguageData, HyphenationStatus.invalidInput);
        Vec!HyphenationNode nodes;
        Vec!HyphenationEdge edges;
        Vec!ubyte weights;
        Vec!dchar keys;
        Vec!HyphenationException exceptions;
        Vec!HyphenationBreakDraft breaks;
        Vec!HyphenationVisit visits;
        nodes_.length = counts[0];
        nodes.length = counts[0];
        visits.length = counts[0];
        edges_.length = counts[1];
        edges.length = counts[1];
        weights_.length = counts[2];
        weights.length = counts[2];
        keys_.length = counts[3];
        keys.length = counts[3];
        exceptions_.length = counts[4];
        exceptions.length = counts[4];
        breaks_.length = counts[5];
        breaks.length = counts[5];
        auto work = HyphenationWork(size_t.max, size_t.max, size_t.max);
        HyphenationResult r;
        // The resource borrows the vectors beside it, whose storage is on the
        // heap and never grown again, and `encoded`, the caller's to keep: a
        // loan within one value, which the compiler cannot follow.
        () @trusted {
            parseHyphenationResource(resource_,
                HyphenationStorage(nodes_[], edges_[], weights_[], keys_[], exceptions_[], breaks_[]), encoded,
                HyphenationStaging(nodes[], edges[], weights[], keys[], exceptions[], breaks[]), visits[], work, r);
        }();
        if (!r.succeeded)
            return layoutErr!size_t(LayoutErrorKind.invalidLanguageData, r.status);
        bytes = encoded;
        minima = m;
        return layoutOk(encoded.length);
    }
}

private bool readCounts(scope const(ubyte)[] b, out uint[6] counts) @safe pure nothrow @nogc
{
    size_t at = 8;
    bool number(out uint n)
    {
        if (b.length < at || b.length - at < 4)
            return false;
        n = b[at] | uint(b[at + 1]) << 8 | uint(b[at + 2]) << 16 | uint(b[at + 3]) << 24;
        at += 4;
        return true;
    }
    uint n;
    foreach (_; 0 .. 6)
    {
        if (!number(n) || b.length - at < n)
            return false;
        at += n;
    }
    static immutable uint[6] sizes = [16, 8, 1, 4, 16, 24];
    ulong total;
    foreach (i, ref c; counts)
    {
        if (!number(c))
            return false;
        total += ulong(c) * sizes[i];
    }
    return total <= b.length - at;
}

/// Scratch for `hyphenateWords`, reused across paragraphs.
package struct HyphenScratch
{
    // The word in lower case: its UTF-8, scalars, their spans, and the
    // grapheme cluster boundaries.
    private Vec!char source;
    private Vec!dchar key;
    private Vec!UnicodeSourceSpan spans;
    private Vec!size_t clusters;
    private Vec!ubyte weights;
    private Vec!size_t boundaries;
    private Vec!HyphenationCandidateDraft drafts;
    private Vec!HyphenationCandidate candidates;
}

private bool letter(in UtfToken t) @safe pure nothrow @nogc
{
    if (t.kind != UtfTokenKind.scalar)
        return false;
    if (t.scalar < 0x80)
        return (t.scalar | 0x20) >= 'a' && (t.scalar | 0x20) <= 'z';
    const gc = generalCategory(t.scalar);
    return gc >= GeneralCategory.L && gc <= GeneralCategory.Lu || gc >= GeneralCategory.M && gc <= GeneralCategory.Mn;
}

private bool digit(in UtfToken t) @safe pure nothrow @nogc
{
    const gc = generalCategory(t.scalar);
    return gc >= GeneralCategory.N && gc <= GeneralCategory.No;
}

/*
Whether what stands at `tokens[k]`, beside a word, makes it part of something
longer that patterns know nothing of: a letter (the word goes on in another
item), a digit, a soft hyphen (its author said where the word breaks: CSS
Text 3 §5.4), or a mark between letters or digits other than an apostrophe or
a hyphen, as in `example.com` or `snake_case`. `onward` is the next token
away from the word.
*/
private bool partOfMore(scope const(UtfToken)[] tokens, size_t k, size_t onward) @safe pure nothrow @nogc
{
    if (k >= tokens.length)
        return false;
    const t = tokens[k];
    if (t.scalar == ' ')
        return false;
    if (letter(t) || digit(t) || t.scalar == 0xAD)
        return true;
    switch (t.scalar)
    {
    case '\'', '-', 0x2019, 0x2010, 0x2011, 0x2013, 0x2014:
        return false;
    default:
        const gc = generalCategory(t.scalar);
        if (gc >= GeneralCategory.Z && gc <= GeneralCategory.Zs || t.scalar < ' ' || t.scalar == 0x200B)
            return false;
        return onward < tokens.length && (letter(tokens[onward]) || digit(tokens[onward]));
    }
}

/**
Calls `at(k)` for every token `k` in `from .. to` (one segment's) before
which a word in it may take a hyphen, in order.
*/
package void hyphenateWords(ref const Hyphenator h, scope const(UtfToken)[] tokens, size_t from, size_t to,
    ref HyphenScratch s, scope void delegate(size_t k) @safe nothrow @nogc at) @safe nothrow @nogc
{
    const least = h.minima.left + h.minima.right;
    for (size_t a = from; a < to;)
    {
        if (!letter(tokens[a]))
        {
            ++a;
            continue;
        }
        size_t b = a + 1;
        while (b < to && letter(tokens[b]))
            ++b;
        // (`a - 1` and `a - 2` wrap past the end at the start: no token.)
        if (b - a >= 2 && b - a >= least && b - a <= maxHyphenatedWord && !partOfMore(tokens, a - 1, a - 2)
            && !partOfMore(tokens, b, b + 1))
            hyphenateWord(h, tokens, a, b, s, at);
        a = b;
    }
}

private void hyphenateWord(ref const Hyphenator h, scope const(UtfToken)[] tokens, size_t from, size_t to,
    ref HyphenScratch s, scope void delegate(size_t k) @safe nothrow @nogc at) @safe nothrow @nogc
{
    const n = to - from;
    s.source.clear(releaseStorage: false);
    s.clusters.clear(releaseStorage: false);
    s.key.length = n;
    s.spans.length = n;
    GraphemeBreakState graphemes;
    foreach (i; 0 .. n)
    {
        // Patterns are in lower case: simple mappings only, one scalar for
        // one, so a place in the key is a place in the word.
        const c = unicodeSimpleLower(tokens[from + i].scalar);
        const start = s.source.length;
        if (graphemes.push(c) || i == 0)
            s.clusters ~= start;
        char[4] utf;
        s.source ~= utf[0 .. encodeScalar(c, utf[]).written];
        s.key[i] = c;
        s.spans[i] = UnicodeSourceSpan(start, s.source.length);
    }
    s.clusters ~= s.source.length;
    s.weights.length = n + 3;
    s.boundaries.length = n + 1;
    s.drafts.length = n;
    s.candidates.length = n;

    HyphenationLookup lookup;
    lookup.source = s.source[];
    lookup.word = UnicodeSourceSpan(0, s.source.length);
    lookup.unalteredKey = s.key[];
    lookup.unalteredSourceMap = s.spans[];
    lookup.allowedSourceBoundaries = s.clusters[];
    auto options = HyphenationOptions(leftMinimum: h.minima.left, rightMinimum: h.minima.right,
        patternFragments: HyphenationFragments(preBreak: "-"));
    auto output = HyphenationOutput(s.candidates[]);
    auto work = HyphenationWork(size_t.max, size_t.max, size_t.max);
    HyphenationResult r;
    matchHyphenation(output, h.resource_, lookup, options,
        HyphenationMatchScratch(s.weights[], s.boundaries[], s.drafts[]), work, r);
    assert(r.succeeded, "a word's lookup is well formed and its scratch large enough");
    if (!r.succeeded)
        return;
    foreach (ref const c; output.candidates)
        // Only a break that adds a hyphen and keeps the letters: one that
        // respells the word would change the text a line shows.
        if (c.fragments.preBreak == "-" && !c.fragments.postBreak.length && !c.fragments.unbroken.length
            && c.consumedSource.start == c.consumedSource.end && c.lookupPosition > 0 && c.lookupPosition < n)
            at(from + c.lookupPosition);
}
