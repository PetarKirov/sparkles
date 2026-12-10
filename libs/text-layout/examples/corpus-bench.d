#!/usr/bin/env dub
/+ dub.sdl:
    name "corpus_bench"
    dependency "sparkles:text-layout" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"

    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
Measures `sparkles:text-layout` over whole corpora, reporting the same rows
as the pretext comparison's Node script
(`docs/research/text-layout/pretext/experiments/node-bench/bench.ts`), per
UTF-16 code unit so the two read side by side:

```
dub run --single libs/text-layout/examples/corpus-bench.d --build=checked --compiler=ldc2 -- \
    $PRETEXT/corpora/en-gatsby-opening.txt …                   # fixed-advance stand-in
dub run --single … --build=checked --compiler=ldc2 -- --font $SPARKLES_FONTS_PATH/NotoSans.ttf \
    --font $SPARKLES_FONTS_PATH/NotoSansArabic.ttf … CORPUS…   # real shaping
```

Without `--font` every scalar advances 0.55 em (ideographs and emoji 1.1),
the stand-in the Node script installs as its `OffscreenCanvas`. With fonts,
`prepare` shapes every distinct word through HarfBuzz.

Paragraphs are the corpus split at blank lines and trimmed, as in the Node
script; each is prepared once and laid out at ten widths per round.

The materialized lines are checked: before measuring, small fixtures'
records and text (soft hyphens taken and untaken among them) must equal the
ones written out below. Every timed paragraph's records and text are folded
into a checksum outside the timed interval, printed with the row; an
untimed pass makes the same calls, checks each result against the output
contract (`LineRecord`) and must reach the same checksum.
*/
module corpus_bench;

import core.time : MonoTime;
import std.algorithm : map, sum;
import std.array : array;
import std.conv : to;
import std.file : read, readText;
import std.path : baseName;
import std.regex : regex, split;
import std.stdio : writefln;
import std.string : strip;
import std.range : walkLength;
import std.utf : byWchar;

import sparkles.text_layout;

/**
One materialized line: its text's place in the text buffer, its width and
its cursors.

The comparison's output contract, which the JavaScript harnesses check by
the same rule (`docs/research/text-layout/pretext/experiments/lines-contract.mjs`):
a line's text is what it shows. A soft hyphen (U+00AD) it does not break at
shows nothing and is left out; a line that ends at one shows a hyphen,
`-`, at the end of its text, and its width counts it. Whitespace aside, the
lines' texts in order are the paragraph's, each taken soft hyphen shown as
that `-`.
*/
struct LineRecord
{
    size_t textAt, textLength;
    float width;
    Cursor start, end;
}

/**
Every line of `p` at `width`, as pretext's `layoutWithLines` returns it: its
text copied out as a string of its own, its width and its start and end
cursors, one record per line in a list per paragraph. The records and the
text go into storage reused from paragraph to paragraph (a caller-owned
buffer, the D form of the fresh array and strings JavaScript allocates).

Each line's text keeps to the output contract (`LineRecord`). `softHyphens`
is whether the paragraph holds a soft hyphen (`holdsSoftHyphen(p.kinds)`).
`Prepared` stores no such flag: the harness finds it once per paragraph,
after `prepare` and outside both timed intervals (one `memchr` over the
segment kinds), as pretext's segments carry their kind from `prepare`. A
paragraph without one, as every corpus paragraph, has each line's text
copied whole, never scanned for soft hyphens (`materializeShown`).
*/
void materialize(ref const Prepared p, bool softHyphens, float width, ref LineRecord[] records,
    ref char[] text)
{
    records.length = 0;
    records.assumeSafeAppend();
    text.length = 0;
    text.assumeSafeAppend();
    // A soft hyphen is a segment of its own. In a paragraph that holds
    // none, as every corpus paragraph, no line can show or take one, and
    // each line's text is copied whole.
    if (softHyphens)
        return materializeShown(p, width, records, text);
    walkLines!((in LineRange l) {
        // Inlined, as it was before the soft-hyphen path joined it: left
        // to the inliner, the call costs the copy a tenth.
        pragma(inline, true);
        const t = lineText(p, l);
        records ~= LineRecord(text.length, t.length, l.width, l.start, l.end);
        text ~= t;
    })(p, width);
}

/// `materialize` for a paragraph that holds a soft hyphen: each line's text
/// without one, and with the hyphen of a line that ends at one. Out of
/// line, so the path every corpus paragraph takes is compiled as it was.
pragma(inline, false)
void materializeShown(ref const Prepared p, float width, ref LineRecord[] records, ref char[] text)
{
    walkLines!((in LineRange l) {
        const at = text.length;
        appendShown(text, lineText(p, l), l.hyphenated);
        records ~= LineRecord(at, text.length - at, l.width, l.start, l.end);
    })(p, width);
}

/// Whether `kinds` holds a soft hyphen: one `memchr`.
bool holdsSoftHyphen(in SegmentKind[] kinds) @safe pure nothrow @nogc
{
    import core.stdc.string : memchr;

    static assert(SegmentKind.sizeof == 1);
    // memchr reads exactly kinds.length bytes from kinds.ptr.
    return (() @trusted => memchr(kinds.ptr, SegmentKind.softHyphen, kinds.length))() !is null;
}

/// Appends `t` to `text`, every soft hyphen (U+00AD, `C2 AD`) left out,
/// then the hyphen of a line `hyphenated` at one. Out of line: no corpus
/// line takes it, and the copy every line makes stays as it was.
pragma(inline, false)
void appendShown(ref char[] text, in char[] t, bool hyphenated) @safe pure nothrow
{
    for (size_t i = 0; i < t.length; ++i)
    {
        if (t[i] == '\xC2' && i + 1 < t.length && t[i + 1] == '\xAD')
            ++i;
        else
            text ~= t[i];
    }
    if (hyphenated)
        text ~= '-';
}

/**
Checks `records` and `text` against the output contract (`LineRecord`) for
the paragraph `squeezed`, its scalars with whitespace left out
(`squeeze`). Returns how many soft hyphens the lines took; throws on a
violation, naming `where`.
*/
size_t checkLines(in LineRecord[] records, in char[] text, in dchar[] squeezed, lazy string where)
{
    import std.exception : enforce;
    import std.uni : isWhite;
    import std.utf : decode;

    enum dchar shy = '\u00AD';
    size_t at, hyphens;
    // One scalar of a line's text; `last` when no other but whitespace
    // follows it on its line.
    void take(dchar c, bool last)
    {
        enforce(c != shy, where ~ ": a line shows a soft hyphen");
        if (last && c == '-' && at < squeezed.length && squeezed[at] == shy)
        {
            ++at;
            ++hyphens;
            return;
        }
        while (at < squeezed.length && squeezed[at] == shy)
            ++at;
        enforce(at < squeezed.length && squeezed[at] == c, where ~ ": the lines' text is not the paragraph's");
        ++at;
    }
    // As `lines-contract.mjs` checks: a paragraph has a line, and every
    // line a non-negative width (here also finite).
    enforce(records.length > 0, where ~ ": no lines");
    // Decoded in place, nothing allocated: the next paragraph's timed
    // call finds the heap as the last one left it.
    foreach (ref rec; records)
    {
        enforce(rec.width >= 0 && rec.width < float.infinity, where ~ ": a line's width is not a width");
        const t = text[rec.textAt .. rec.textAt + rec.textLength];
        dchar pending;
        bool held;
        for (size_t i = 0; i < t.length;)
        {
            const c = decode(t, i);
            if (c.isWhite)
                continue;
            if (held)
                take(pending, false);
            pending = c;
            held = true;
        }
        if (held)
            take(pending, true);
    }
    while (at < squeezed.length && squeezed[at] == shy)
        ++at;
    enforce(at == squeezed.length, where ~ ": the lines leave out the paragraph's end");
    return hyphens;
}

/// `s`'s scalars, whitespace left out.
dchar[] squeeze(in char[] s)
{
    import std.algorithm : filter;
    import std.uni : isWhite;
    import std.utf : byDchar;

    return s.byDchar.filter!(c => !c.isWhite).array;
}

/// Folds every field of `records` and every byte of `text` into `h` (FNV-1a).
ulong checksum(ulong h, in LineRecord[] records, in char[] text) @safe pure nothrow @nogc
{
    enum ulong prime = 0x100000001b3;
    void mix(ulong v)
    {
        foreach (k; 0 .. 8)
        {
            h ^= (v >> (8 * k)) & 0xFF;
            h *= prime;
        }
    }
    foreach (ref rec; records)
    {
        mix(rec.textAt);
        mix(rec.textLength);
        mix((() @trusted => *cast(const uint*) &rec.width)());
        mix(rec.start.segment);
        mix(rec.start.cluster);
        mix(rec.end.segment);
        mix(rec.end.cluster);
    }
    mix(records.length);
    foreach (c; text)
        mix(c);
    mix(text.length);
    return h;
}

enum ulong checksumSeed = 0xcbf29ce484222325;

/// The materialization of a small fixture against its records written out:
/// three words of four 8.8 px letters at 40 px, a word a line.
void checkFixture()
{
    import std.exception : enforce;
    auto engine = new TextEngine;
    const font = Font(FontStack(engine.fixedFace(550).value), 16);
    Prepared p;
    prepare(*engine, p, "aaaa bbbb cccc", font).value;
    LineRecord[] records;
    char[] text;
    materialize(p, holdsSoftHyphen(p.kinds), 40, records, text);
    static immutable LineRecord[3] expected = [
        LineRecord(0, 4, 4 * 8.8f, Cursor(0, 0), Cursor(2, 0)),
        LineRecord(4, 4, 4 * 8.8f, Cursor(2, 0), Cursor(4, 0)),
        LineRecord(8, 4, 4 * 8.8f, Cursor(4, 0), Cursor(5, 0)),
    ];
    enforce(text == "aaaabbbbcccc", "corpus-bench: fixture text " ~ text.idup);
    enforce(records == expected[], "corpus-bench: fixture records differ");
    enforce(checksum(checksumSeed, records, text) == checksum(checksumSeed, expected[], "aaaabbbbcccc"),
        "corpus-bench: fixture checksum differs");
    enforce(checkLines(records, text, squeeze("aaaa bbbb cccc"), "fixture") == 0);

    // Soft hyphens, by the contract: untaken, one shows nothing; taken, the
    // line ends in a hyphen its width counts.
    enum shyText = "co\u00ADoperate";
    bool near(float got, double want) => got > want - 1e-3 && got < want + 1e-3;
    prepare(*engine, p, shyText, font).value;
    materialize(p, holdsSoftHyphen(p.kinds), 1000, records, text);
    enforce(text == "cooperate" && records.length == 1 && near(records[0].width, 9 * 8.8),
        "corpus-bench: an untaken soft hyphen " ~ text.idup ~ " " ~ records.to!string);
    enforce(checkLines(records, text, squeeze(shyText), "untaken fixture") == 0);
    materialize(p, holdsSoftHyphen(p.kinds), 9 * 8.8f - 1, records, text);
    enforce(text == "co-operate" && records.length == 2 && records[0].textLength == 3
        && near(records[0].width, 3 * 8.8) && near(records[1].width, 7 * 8.8),
        "corpus-bench: a taken soft hyphen " ~ text.idup ~ " " ~ records.to!string);
    enforce(checkLines(records, text, squeeze(shyText), "taken fixture") == 1);
}

void main(string[] args)
{
    checkFixture();
    string[] fonts, corpora;
    size_t prepareRounds; // `--prepare-only N`: re-prepare N times and stop (for profiling)
    PrepareOptions options; // `--no-bidi`: measure only, as pretext's prepare() does
    for (size_t i = 1; i < args.length; ++i)
    {
        import std.conv : to;
        if (args[i] == "--font" && i + 1 < args.length)
            fonts ~= args[++i];
        else if (args[i] == "--no-bidi")
            options.resolveBidi = false;
        else if (args[i] == "--prepare-only" && i + 1 < args.length)
            prepareRounds = args[++i].to!size_t;
        else
            corpora ~= args[i];
    }
    ubyte[][] fontBytes;
    foreach (f; fonts)
        fontBytes ~= cast(ubyte[]) read(f);

    foreach (path; corpora)
    {
        string[] paras;
        foreach (part; readText(path).split(regex(`\n\s*\n`)))
        {
            const s = part.strip;
            if (s.length)
                paras ~= s.idup;
        }
        const units = paras.map!(p => p.byWchar.walkLength).sum;

        auto engine = new TextEngine; // ~1 KiB of owners; the faces live off the GC heap
        Font font;
        if (fontBytes.length)
        {
            FaceId[FontStack.capacity] ids;
            size_t n;
            foreach (b; fontBytes)
                ids[n++] = engine.openFace(b).value;
            font = Font(FontStack(ids[0 .. n]), 16);
        }
        else
        {
            const id = engine.fixedFace(550).value;
            font = Font(FontStack(id), 16);
        }

        auto prepared = new Prepared[paras.length];
        auto t0 = MonoTime.currTime;
        foreach (i, p; paras)
            prepare(*engine, prepared[i], p, font, options).value;
        const tNew = (MonoTime.currTime - t0).total!"nsecs";
        // Seen: every word cached, each paragraph into a new `Prepared`,
        // as pretext's `prepare` returns a new result.
        auto again = new Prepared[paras.length];
        t0 = MonoTime.currTime;
        foreach (i, p; paras)
            prepare(*engine, again[i], p, font, options).value;
        const tSeen = (MonoTime.currTime - t0).total!"nsecs";
        // Reused: seen again, into the storage of the last run, which
        // pretext has no form of.
        t0 = MonoTime.currTime;
        foreach (i, p; paras)
            prepare(*engine, again[i], p, font, options).value;
        const tReused = (MonoTime.currTime - t0).total!"nsecs";
        if (prepareRounds)
        {
            foreach (r; 0 .. prepareRounds)
                foreach (i, p; paras)
                    prepare(*engine, prepared[i], p, font, options).value;
            writefln("%s: %s re-prepare rounds", baseName(path), prepareRounds);
            continue;
        }

        static immutable float[10] widths = [200, 240, 280, 320, 360, 400, 480, 560, 640, 720];
        size_t lines;
        foreach (r; 0 .. 20)
            foreach (w; widths)
                foreach (ref p; prepared)
                    lines += countLines(p, w);
        enum rounds = 50;
        t0 = MonoTime.currTime;
        foreach (r; 0 .. rounds)
            foreach (w; widths)
                foreach (ref p; prepared)
                    lines += countLines(p, w + r * 0.25f);
        const tLayout = (MonoTime.currTime - t0).total!"nsecs" / double(rounds * widths.length);

        // Every line materialized (`materialize`), each paragraph timed on
        // its own so that its records and text are checksummed outside the
        // timed interval, before the next paragraph reuses the storage.
        // Whether each paragraph holds a soft hyphen, found untimed (`materialize`).
        const softHyphens = prepared.map!((ref p) => holdsSoftHyphen(p.kinds)).array;
        LineRecord[] records;
        char[] text;
        records.reserve(4096);
        text.reserve(1 << 20);
        ulong sum = checksumSeed;
        long linesNs;
        foreach (r; 0 .. rounds)
            foreach (i, ref p; prepared)
            {
                t0 = MonoTime.currTime;
                materialize(p, softHyphens[i], 320 + r * 0.25f, records, text);
                linesNs += (MonoTime.currTime - t0).total!"nsecs";
                sum = checksum(sum, records, text);
            }
        const tLines = linesNs / double(rounds);
        // The same calls again, untimed, each result checked against the
        // output contract before it is folded in. The checksums must agree:
        // the timed calls' records and text are, field for field and byte
        // for byte, ones that passed. (Checked between the timed calls, the
        // check's own work slowed the calls after it by a fifth.)
        const squeezed = paras.map!squeeze.array;
        ulong checked = checksumSeed;
        foreach (r; 0 .. rounds)
            foreach (i, ref p; prepared)
            {
                materialize(p, softHyphens[i], 320 + r * 0.25f, records, text);
                checkLines(records, text, squeezed[i], baseName(path));
                checked = checksum(checked, records, text);
            }
        if (checked != sum)
            throw new Exception(baseName(path) ~ ": the timed lines differ from the checked ones");

        size_t memory;
        foreach (ref p; prepared)
            memory += p.bytes;

        writefln("%-36s paras=%5d units=%7d  prepare(new)=%7.1f ns/unit  prepare(seen)=%6.1f ns/unit"
            ~ "  prepare(reused)=%6.1f ns/unit  layout=%5.2f ns/unit (%7.1f µs/corpus)  lines+text=%5.2f ns/unit  mem=%5.1f B/unit  [%d %016x]",
            baseName(path), paras.length, units, tNew / double(units), tSeen / double(units), tReused / double(units),
            tLayout / units, tLayout / 1000, tLines / units, double(memory) / units, lines % 7, sum);
    }
}
