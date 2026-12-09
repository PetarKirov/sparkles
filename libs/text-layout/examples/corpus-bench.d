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

void main(string[] args)
{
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

        size_t bytes;
        t0 = MonoTime.currTime;
        foreach (r; 0 .. rounds)
            foreach (ref p; prepared)
                walkLines!((in LineRange l) { bytes += lineText(p, l).length; })(p, 320 + r * 0.25f);
        const tLines = (MonoTime.currTime - t0).total!"nsecs" / double(rounds);

        size_t memory;
        foreach (ref p; prepared)
            memory += p.bytes;

        writefln("%-36s paras=%5d units=%7d  prepare(new)=%7.1f ns/unit  prepare(seen)=%6.1f ns/unit"
            ~ "  prepare(reused)=%6.1f ns/unit  layout=%5.2f ns/unit (%7.1f µs/corpus)  lines+text=%5.2f ns/unit  mem=%5.1f B/unit  [%d %d]",
            baseName(path), paras.length, units, tNew / double(units), tSeen / double(units), tReused / double(units),
            tLayout / units, tLayout / 1000, tLines / units, double(memory) / units, lines % 7, bytes % 7);
    }
}
