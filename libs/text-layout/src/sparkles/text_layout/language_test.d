/**
`sparkles:text-layout` with language data: hyphenation patterns, word lists
and line-break modes, from inline data and from the sources in
`$SPARKLES_LANGUAGE_DATA`.
*/
module sparkles.text_layout.language_test;

version (unittest):

import std.algorithm : canFind, filter, map;
import std.array : array, join, replace, split;
import std.conv : text, to;
import std.file : exists, readText;
import std.path : buildPath;
import std.process : environment;
import std.random : Random, uniform;

import sparkles.test_runner.skip : skipTest;
import sparkles.text_layout;
import sparkles.text_layout.font : fixedSetup;
import sparkles.text_layout.language_compiler;

private enum shy = "\u00AD";

private string source(string name) @safe
{
    const dir = environment.get("SPARKLES_LANGUAGE_DATA", "");
    if (!dir.length)
        skipTest("$SPARKLES_LANGUAGE_DATA is unset");
    const path = buildPath(dir, name);
    assert(exists(path), path);
    return readText(path);
}

private ubyte[] patterns(string name) @safe
    => compileHyphenation(parseTexPatterns(source("patterns/hyph-" ~ name ~ ".tex"), "see the file"));

// `p`'s text with `between` at every place a line may break inside a word:
// at soft hyphens of no bytes.
private string marked(ref const Prepared p, string between = "-") @safe
{
    string r;
    foreach (i; 0 .. p.length)
        r ~= p.kinds[i] == SegmentKind.softHyphen && p.starts[i] == p.starts[i + 1] ? between
            : p.segmentText(i).idup;
    return r;
}

// `p`'s text with '|' where a line may end, but at its end.
private string breaks(ref const Prepared p) @safe
{
    string r;
    foreach (i; 0 .. p.length)
    {
        r ~= p.segmentText(i);
        if (i + 1 < p.length && p.flags[i] & SegmentFlag.breakAfter)
            r ~= '|';
    }
    return r;
}

private string[] greedy(ref const Prepared p, float width) @safe
{
    string[] lines;
    walkLines!((in LineRange l) {
        lines ~= text(lineText(p, l).idup.replace(shy, ""), l.hyphenated ? "-" : "", "@", l.width);
    })(p, width);
    return lines;
}

// ─── Hyphenation ────────────────────────────────────────────────────────────

private enum toy = PatternSource(["1b", "1c", "1d", "2bb", "a2ba"], ["ta-ble", "present"], "xx", "CC0-1.0");

@("text_layout.hyphenate.places")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const id = e.openHyphenation(compileHyphenation(toy), HyphenationMinima(2, 2)).value;
    assert(e.hyphenation(id).language == "xx" && e.hyphenation(id).sourceLicense == "CC0-1.0");
    Prepared p;
    string at(string s, PrepareOptions o = PrepareOptions.init)
    {
        o.hyphenation = id;
        assert(prepare(e, p, s, f, o).hasValue);
        assert(p.text == s, "the text is never changed");
        return marked(p);
    }
    // Minima: no break before the second letter or after the last but one.
    assert(at("eceded") == "ece-ded" && at("abeb") == "abeb");
    // Capitals are looked up in lower case, and stay as written.
    assert(at("ECEDED Eceded") == "ECE-DED Ece-ded");
    // An exception replaces what patterns say, one that forbids included.
    assert(at("table, (Present) aabee") == "ta-ble, (Present) aa-bee");
    // The author's soft hyphens stand alone; parts of a compound are words.
    assert(at("ece\u00ADded") == "ece\u00ADded" && at("eceded-eceded") == "ece-ded-ece-ded");
    // Names of files and hosts, numbers and other scripts are no words.
    assert(at("eceded.eceded eceded_x eceded2 3eceded") == "eceded.eceded eceded_x eceded2 3eceded");
    assert(at("eceded. eceded's") == "ece-ded. ece-ded's");
    assert(at("ee\u0301deded") == "ee\u0301-de-ded", at("ee\u0301deded"));
    assert(at("eceded", PrepareOptions(lineBreak: LineBreak.anywhere)) == "eceded");
}

@("text_layout.hyphenate.items")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const id = e.openHyphenation(compileHyphenation(toy), HyphenationMinima(2, 2)).value;
    const other = e.openHyphenation(compileHyphenation(PatternSource(["e1c"], null, "yy", "CC0-1.0")),
        HyphenationMinima(1, 1)).value;
    Prepared p;
    string at(InlineItem[] items, HyphenationId paragraph)
    {
        assert(prepareInline(e, p, items, PrepareOptions(hyphenation: paragraph)).hasValue);
        return marked(p);
    }
    InlineItem item(string s, HyphenationId h = HyphenationId.init)
    {
        auto it = InlineItem.of(s, f);
        it.hyphenation = h;
        return it;
    }
    // Each item by its own patterns, or the paragraph's.
    assert(at([item("eceded "), item("eceded ", other), item("eceded", HyphenationId.off)], id)
        == "ece-ded e-ceded eceded");
    assert(at([item("eceded "), item("eceded", id)], HyphenationId.init) == "eceded ece-ded");
    // A word that goes on in another item is left whole.
    assert(at([item("ece"), item("deded eceded")], id) == "ecededed ece-ded");
    auto held = item("eceded");
    held.nowrap = true;
    assert(at([held, InlineItem.of("eceded", f, true)], id) == "ecededeceded");
}

// Hyphenated by its patterns, a paragraph is set as if a soft hyphen stood
// at each place: the same lines, widths and runs, greedily and optimally.
private void checkAgainstSoftHyphens(ref TextEngine e, Font f, HyphenationId id, string s) @safe
{
    Prepared auto_, typed;
    assert(prepare(e, auto_, s, f, PrepareOptions(hyphenation: id)).hasValue);
    assert(prepare(e, typed, marked(auto_, shy), f).hasValue);
    assert(auto_.text == s && auto_.length == typed.length);
    assert(auto_.kinds == typed.kinds && auto_.widths == typed.widths && auto_.flags == typed.flags);
    assert(auto_.minContent == typed.minContent && naturalWidth(auto_) == naturalWidth(typed));
    OptimalBreaker a, b;
    static string[] runs(ref const Prepared p, in LineRange l)
    {
        string[] r;
        lineRuns!((LineRun run) { r ~= text(run.text, "@", run.x, "+", run.width, run.hyphen ? " hyphen" : ""); })(
            p, l, PaintOptions(300));
        return r;
    }
    for (float w = 10; w < 420; w += 7.3f)
    {
        assert(greedy(auto_, w) == greedy(typed, w));
        const x = a.breakLines(auto_, w), y = b.breakLines(typed, w);
        assert(x.hasValue == y.hasValue);
        if (x.hasError)
            continue;
        assert(x.value.length == y.value.length);
        foreach (i, ref l; x.value)
        {
            assert(l.range == y.value[i].range && l.ratio == y.value[i].ratio);
            assert(runs(auto_, l.range) == runs(typed, l.range));
        }
    }
}

private immutable prose = "Traditional typesetting systems addressed this problem through a combination of "
    ~ "techniques: hyphenation dictionaries that permitted words to break at syllable boundaries, and global "
    ~ "optimization algorithms that evaluated thousands of possible line-break combinations.";

@("text_layout.hyphenate.asSoftHyphens")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const id = e.openHyphenation(compileHyphenation(toy), HyphenationMinima(2, 2)).value;
    checkAgainstSoftHyphens(e, f, id, prose);
}

@("text_layout.hyphenate.english")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const id = e.openHyphenation(patterns("en-us")).value;
    assert(e.hyphenation(id).language == "en-us");
    checkAgainstSoftHyphens(e, f, id, prose);
    Prepared p;
    // As TeX sets them (`\showhyphens`), exceptions included.
    assert(prepare(e, p, "hyphenation algorithm typesetting comprehension Associate project table",
        f, PrepareOptions(hyphenation: id)).hasValue);
    assert(marked(p) == "hy-phen-ation al-go-rithm type-set-ting com-pre-hen-sion As-so-ciate project ta-ble",
        marked(p));
}

@("text_layout.hyphenate.german")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const id = e.openHyphenation(patterns("de-1996"), HyphenationMinima(2, 2)).value;
    Prepared p;
    assert(prepare(e, p, "Silbentrennung Übergrößen Donaudampfschifffahrt", f,
        PrepareOptions(hyphenation: id)).hasValue);
    assert(marked(p) == "Sil-ben-tren-nung Über-grö-ßen Do-nau-dampf-schiff-fahrt", marked(p));
}

@("text_layout.hyphenate.openHyphenation.rejects")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const bytes = compileHyphenation(toy);
    foreach (n; 0 .. bytes.length)
        assert(e.openHyphenation(bytes[0 .. n]).error.kind == LayoutErrorKind.invalidLanguageData);
    auto changed = bytes.dup;
    changed[$ - 1] ^= 1;
    assert(e.openHyphenation(changed).error.kind == LayoutErrorKind.invalidLanguageData);
    // Opened once, whoever asks; the same bytes under other minima are other patterns.
    const id = e.openHyphenation(bytes).value;
    assert(e.openHyphenation(bytes).value == id);
    assert(e.openHyphenation(bytes, HyphenationMinima(3, 3)).value != id);
    Prepared p;
    assert(prepare(e, p, "a", f, PrepareOptions(hyphenation: HyphenationId(9))).error.kind
        == LayoutErrorKind.unknownLanguage);
    assert(prepare(e, p, "a", f, PrepareOptions(words: WordListId(0))).error.kind == LayoutErrorKind.unknownLanguage);
    // Another thread's engine has the same data under the same ids.
    TextEngine copy;
    assert(copy.openFacesOf(e).hasValue && copy.has(id) && copy.hyphenation(id) == e.hyphenation(id));
}

// ─── Line-break modes ───────────────────────────────────────────────────────

@("text_layout.tailoring.lineBreak")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    string at(string s, LineBreak mode, bool cj = true)
    {
        assert(prepare(e, p, s, f, PrepareOptions(lineBreak: mode, chineseOrJapanese: cj)).hasValue);
        return breaks(p);
    }
    alias L = LineBreak;
    static struct Row
    {
        string text, strict, normal, loose, looseElsewhere;
    }
    // CSS Text 3 §5.3's list, one of each.
    foreach (r; [
        Row("ニャー", "ニャー", "ニ|ャ|ー", "ニ|ャ|ー", "ニ|ャ|ー"), // small kana, the prolonged sound mark
        Row("時々", "時々", "時々", "時|々", "時|々"),               // an iteration mark
        Row("時……", "時……", "時……", "時…|…", "時…|…"),           // inseparable characters
        Row("三〜五", "三〜|五", "三|〜|五", "三|〜|五", "三|〜|五"), // a wave dash
        Row("中・点", "中・|点", "中・|点", "中|・|点", "中・|点"),   // centred punctuation
        Row("何！", "何！", "何！", "何|！", "何！"),
        Row("百％", "百％", "百％", "百|％", "百％"),                 // a suffix, a prefix
        Row("￥百", "￥百", "￥百", "￥|百", "￥百"),
        Row("東–京", "東–|京", "東–|京", "東|–|京", "東–|京"),       // a hyphen after an ideograph
        Row("（ー。」", "（ー。」", "（ー。」", "（ー。」", "（ー。」"), // brackets and stops hold in every mode
    ])
    {
        assert(at(r.text, L.automatic) == r.strict, r.text);
        assert(at(r.text, L.strict) == r.strict, r.text);
        assert(at(r.text, L.normal) == r.normal, at(r.text, L.normal));
        assert(at(r.text, L.loose) == r.loose, at(r.text, L.loose));
        if (r.text != "三〜五")
            assert(at(r.text, L.loose, false) == r.looseElsewhere, at(r.text, L.loose, false));
    }
    assert(at("三〜五", L.normal, false) == "三〜|五");
    // Latin text is the same in every mode but `anywhere`.
    foreach (mode; [L.strict, L.normal, L.loose])
        assert(at("a (b) 50% $5 c-d… e", mode) == at("a (b) 50% $5 c-d… e", L.automatic));
}

@("text_layout.tailoring.anywhere")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    Prepared p;
    string at(string s, WordBreak wb = WordBreak.normal)
    {
        assert(prepare(e, p, s, f, PrepareOptions(lineBreak: LineBreak.anywhere, wordBreak: wb)).hasValue);
        return breaks(p);
    }
    assert(at("ab, (c)") == "a|b|,| |(|c|)" || at("ab, (c)") == "a|b|, |(|c|)", at("ab, (c)"));
    assert(at("e\u0301a\u00A0b") == "e\u0301|a|\u00A0|b");
    assert(at("春天。", WordBreak.keepAll) == "春|天|。");
    assert(at("سلام") == "سلا|م", at("سلام")); // only after alef, which does not join
    // Each line takes as many clusters as fit.
    assert(prepare(e, p, "abcdefg", f, PrepareOptions(lineBreak: LineBreak.anywhere)).hasValue);
    assert(greedy(p, 15) == ["abc@15", "def@15", "g@5"] && p.minContent == 5);
    // Nothing is hyphenated, at a soft hyphen neither.
    assert(prepare(e, p, "ab\u00ADcd", f, PrepareOptions(lineBreak: LineBreak.anywhere)).hasValue);
    LineRange line;
    assert(nextLine(p, 15, Cursor.init, line) && !line.hyphenated && line.width == 15);
}

// ─── Words ──────────────────────────────────────────────────────────────────

@("text_layout.word_list.prepare")
@safe unittest
{
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const words = e.openWordList(compileWordList(["ภาษา", "ไทย"], WordListSource("two", "CC0-1.0"))).value;
    assert(e.wordList(words).name == "two");
    Prepared p;
    assert(prepare(e, p, "ภาษาไทย", f).hasValue && breaks(p) == "ภาษาไทย");
    assert(prepare(e, p, "ภาษาไทย", f, PrepareOptions(words: words)).hasValue && breaks(p) == "ภาษา|ไทย");
    // `keepAll` keeps letters together, not words a dictionary parted.
    assert(prepare(e, p, "ภาษาไทย春天", f, PrepareOptions(words: words, wordBreak: WordBreak.keepAll)).hasValue);
    assert(breaks(p) == "ภาษา|ไทย春天", breaks(p));
    // A word may run over from one item to the next.
    assert(prepareInline(e, p, [InlineItem.of("ภา", f), InlineItem.of("ษาไทย", f)], PrepareOptions(words: words))
        .hasValue && breaks(p) == "ภาษา|ไทย");
}

private string[] listOf(string name) @safe
    => parseWordLines(source("word-lists/" ~ name ~ "dict.txt"));

@("text_layout.word_list.icu")
@safe unittest
{
    // One list for the four scripts, which share no letter.
    const all = ["thai", "lao", "khmer", "burmese"].map!listOf.array;
    const bytes = compileWordList(all.join, WordListSource("icu-78.3", "Unicode-3.0"));
    TextEngine e;
    Font f;
    fixedSetup(e, f);
    const id = e.openWordList(bytes).value;
    Prepared p;
    string at(string s)
    {
        assert(prepare(e, p, s, f, PrepareOptions(words: id)).hasValue);
        return breaks(p);
    }
    assert(at("ภาษาไทยเป็นภาษาที่มีระดับเสียง") == "ภาษา|ไทย|เป็น|ภาษา|ที่|มี|ระดับ|เสียง", at("ภาษาไทยเป็นภาษาที่มีระดับเสียง"));
    assert(at("ພາສາລາວ") == "ພາສາ|ລາວ", at("ພາສາລາວ"));
    assert(at("ខ្ញុំរៀនភាសាខ្មែរ") == "ខ្ញុំ|រៀន|ភាសាខ្មែរ", at("ខ្ញុំរៀនភាសាខ្មែរ")); // "Khmer language" is one word there
    assert(at("မြန်မာစကား") == "မြန်မာ|စကား", at("မြန်မာစကား"));

    // Every word the compiler kept is found again. Words written together are
    // parted at grapheme boundaries with nothing lost, and mostly into words
    // of the list (a mark opening the next one may hold two together).
    auto list = &e.wordList(id);
    auto rng = Random(7);
    size_t pieces, known;
    foreach (words; all)
    {
        const whole = words.filter!(w => list.contains(w.to!dstring)).array;
        assert(whole.length * 100 > words.length * 95);
        foreach (_; 0 .. 40)
        {
            string s;
            foreach (_2; 0 .. 6)
                s ~= whole[uniform(0, whole.length, rng)];
            const parted = at(s);
            assert(parted.replace("|", "") == s);
            foreach (piece; parted.split('|'))
            {
                ++pieces;
                known += list.contains(piece.to!dstring);
            }
        }
    }
    assert(known * 100 > pieces * 95, text(known, " of ", pieces));
}
