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

The materialized lines are checked: before measuring, a small fixture's
records and text must equal the ones written out below, and every timed
paragraph's records and text are folded into a checksum outside the timed
interval, printed with the row.
*/
module corpus_bench;

import core.time : MonoTime;
import std.algorithm : map, sum;
import std.file : read, readText;
import std.path : baseName;
import std.regex : regex, split;
import std.stdio : writefln;
import std.string : strip;
import std.range : walkLength;
import std.utf : byWchar;

import sparkles.text_layout;

/// One materialized line: its text's place in the text buffer, its width
/// and its cursors.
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
*/
void materialize(ref const Prepared p, float width, ref LineRecord[] records, ref char[] text)
{
    records.length = 0;
    records.assumeSafeAppend();
    text.length = 0;
    text.assumeSafeAppend();
    walkLines!((in LineRange l) {
        const t = lineText(p, l);
        records ~= LineRecord(text.length, t.length, l.width, l.start, l.end);
        text ~= t;
    })(p, width);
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
    materialize(p, 40, records, text);
    static immutable LineRecord[3] expected = [
        LineRecord(0, 4, 4 * 8.8f, Cursor(0, 0), Cursor(2, 0)),
        LineRecord(4, 4, 4 * 8.8f, Cursor(2, 0), Cursor(4, 0)),
        LineRecord(8, 4, 4 * 8.8f, Cursor(4, 0), Cursor(5, 0)),
    ];
    enforce(text == "aaaabbbbcccc", "corpus-bench: fixture text " ~ text.idup);
    enforce(records == expected[], "corpus-bench: fixture records differ");
    enforce(checksum(checksumSeed, records, text) == checksum(checksumSeed, expected[], "aaaabbbbcccc"),
        "corpus-bench: fixture checksum differs");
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
        LineRecord[] records;
        char[] text;
        records.reserve(4096);
        text.reserve(1 << 20);
        ulong sum = checksumSeed;
        long linesNs;
        foreach (r; 0 .. rounds)
            foreach (ref p; prepared)
            {
                t0 = MonoTime.currTime;
                materialize(p, 320 + r * 0.25f, records, text);
                linesNs += (MonoTime.currTime - t0).total!"nsecs";
                sum = checksum(sum, records, text);
            }
        const tLines = linesNs / double(rounds);

        size_t memory;
        foreach (ref p; prepared)
            memory += p.bytes;

        writefln("%-36s paras=%5d units=%7d  prepare(new)=%7.1f ns/unit  prepare(seen)=%6.1f ns/unit"
            ~ "  prepare(reused)=%6.1f ns/unit  layout=%5.2f ns/unit (%7.1f µs/corpus)  lines+text=%5.2f ns/unit  mem=%5.1f B/unit  [%d %016x]",
            baseName(path), paras.length, units, tNew / double(units), tSeen / double(units), tReused / double(units),
            tLayout / units, tLayout / 1000, tLines / units, double(memory) / units, lines % 7, sum);
    }
}
