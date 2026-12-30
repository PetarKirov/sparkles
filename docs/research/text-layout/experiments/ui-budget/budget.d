#!/usr/bin/env dub
/+ dub.sdl:
    name "ui_budget"
    dependency "sparkles:text-layout" path="../../../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"

    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
The budget measurement of shaped text in widgets (`STX-M0`,
`docs/specs/ui/shaped-text.md` §9): what preparing a hover popup and a long
document costs in the bundled faces, with the glyph capture a painter reads,
and what the results weigh.

The popup corpus is every documentation comment of the D sources under the
first argument (a hover popup shows one); the document is Markdown pages
under the second, cut at 100 KiB. Paragraphs are split at blank lines.

---
dub run --single budget.d --build=checked --compiler=ldc2 -- apps/hue/src docs/specs/ui
---
*/
module ui_budget;

import core.time : MonoTime;
import std.algorithm : filter, map, sort, startsWith;
import std.array : array, join, split;
import std.file : dirEntries, read, readText, SpanMode;
import std.path : buildPath;
import std.process : environment;
import std.stdio : writefln, writeln;
import std.string : lineSplitter, strip, stripLeft;

import sparkles.font.cluster_shaping : ClusterGlyph;
import sparkles.text_layout;

enum rounds = 5;

/// The documentation comments of a D source, comment markers removed.
string[] docComments(string source)
{
    string[] found, run;
    bool block;
    void end()
    {
        const text = run.join("\n").strip;
        if (text.length)
            found ~= text;
        run = null;
    }
    foreach (line; source.lineSplitter)
    {
        auto s = line.strip;
        if (block)
        {
            const last = s.length >= 2 && s[$ - 2 .. $] == "*/";
            if (last)
                s = s[0 .. $ - 2];
            run ~= s.startsWith("* ") ? s[2 .. $] : s;
            if (last)
            {
                block = false;
                end();
            }
        }
        else if (s.startsWith("///"))
            run ~= s[3 .. $].stripLeft;
        else if (s.startsWith("/**") && (s.length < 5 || s[$ - 2 .. $] != "*/"))
        {
            end();
            block = true;
            run ~= s[3 .. $];
        }
        else
            end();
    }
    end();
    return found;
}

string[] paragraphs(string text) => text.split("\n\n").map!strip.filter!(p => p.length > 0).array;

string[] pages(string dir, string ext)
    => dirEntries(dir, SpanMode.depth).filter!(e => e.isFile && e.name.length > ext.length
        && e.name[$ - ext.length .. $] == ext).map!(e => e.name).array.sort.map!(n => readText(n)).array;

struct Host
{
    TextEngine engine;
    Font font;
    size_t glyphs;

    void open(const(ubyte)[][] bytes)
    {
        FaceId[4] ids;
        foreach (i, b; bytes)
            ids[i] = engine.openFace(b, i == 2 ? 2 : 0, null, i == 3 ? FaceRole.emoji : FaceRole.text).value;
        font = Font(FontStack(ids[0 .. bytes.length]), 14);
        engine.glyphCapture = &count;
    }

    void count(uint, FaceId, float, in ClusterGlyph) @safe nothrow @nogc
    {
        ++glyphs;
    }
}

double us(MonoTime from) => (MonoTime.currTime - from).total!"nsecs" / 1000.0;

void main(string[] args)
{
    const dir = environment.get("SPARKLES_FONTS_PATH");
    assert(dir.length, "run inside the dev shell: SPARKLES_FONTS_PATH is unset");
    const(ubyte)[][] bytes;
    foreach (name; ["NotoSans.ttf", "NotoSansArabic.ttf", "NotoSansCJK-VF.otf.ttc", "NotoColorEmoji.ttf"])
        bytes ~= cast(const(ubyte)[]) read(dir.buildPath(name));

    string[] popups;
    foreach (page; pages(args[1], ".d"))
        popups ~= docComments(page);
    string document = pages(args[2], ".md").join("\n\n");
    document = document[0 .. document.length < 100 * 1024 ? document.length : 100 * 1024];
    while (document.length && (document[$ - 1] & 0xC0) == 0x80 || document[$ - 1] >= 0xC0)
        document = document[0 .. $ - 1];

    // A popup opened in a running window: the faces are open, its words may
    // or may not have been seen. Cold: a fresh engine per popup, for every
    // popup of 1 KiB or more and one in eight of the rest.
    static struct Popup
    {
        size_t length;
        double cold, warm, again;
    }
    auto rows = popups.map!(p => Popup(p.length, double.max, double.max, double.max)).array;
    size_t held, units;
    double opening = double.max;
    auto host = new Host;
    host.open(bytes);
    foreach (round; 0 .. rounds)
        foreach (i, text; popups)
        {
            const blocks = paragraphs(text);
            if (round == 0 && (text.length >= 1024 || i % 8 == 0))
            {
                auto fresh = new Host;
                const opened = MonoTime.currTime;
                fresh.open(bytes);
                const o = us(opened);
                opening = o < opening ? o : opening;
                auto made = new Prepared[](blocks.length);
                const t = MonoTime.currTime;
                foreach (k, b; blocks)
                    cast(void) prepare(fresh.engine, made[k], b, fresh.font);
                const c = us(t);
                rows[i].cold = c < rows[i].cold ? c : rows[i].cold;
            }
            auto made = new Prepared[](blocks.length);
            const t = MonoTime.currTime;
            foreach (k, b; blocks)
                cast(void) prepare(host.engine, made[k], b, host.font);
            const w = us(t);
            rows[i].warm = w < rows[i].warm ? w : rows[i].warm;
            const l = MonoTime.currTime;
            size_t lines;
            foreach (ref p; made)
                lines += countLines(p, 420);
            const a = us(l);
            rows[i].again = a < rows[i].again ? a : rows[i].again;
            if (round == 0)
            {
                units += text.length;
                foreach (ref p; made)
                    held += p.bytes;
            }
        }

    writefln("popups: %s, %s bytes; opening the faces: %.0f us", popups.length, units, opening);
    writeln("  size           count   cold p50     p95     max (us)   warm p50     p95     max   relayout max");
    foreach (band; [[0, 256], [256, 1024], [1024, 4096], [4096, int.max]])
    {
        auto in_ = rows.filter!(r => r.length >= band[0] && r.length < band[1]).array;
        if (!in_.length)
            continue;
        double pick(alias field)(double q)
        {
            auto v = in_.map!(r => __traits(getMember, r, field)).filter!(v => v < double.max).array.sort.array;
            return v[cast(size_t)((v.length - 1) * q)];
        }
        writefln("    %4s-%-7s %6s   %8.0f %7.0f %7.0f        %8.0f %7.0f %7.0f   %8.1f", band[0],
            band[1] == int.max ? "" : text_(band[1]), in_.length, pick!"cold"(0.5), pick!"cold"(0.95),
            pick!"cold"(1), pick!"warm"(0.5), pick!"warm"(0.95), pick!"warm"(1), pick!"again"(1));
    }
    writefln("  held prepared: %.1f bytes per source byte, %.1f KiB in all", double(held) / units, held / 1024.0);

    const blocks = paragraphs(document);
    double cold = double.max, relayout = double.max;
    size_t bytesHeld, glyphs, lines;
    foreach (_; 0 .. rounds)
    {
        auto fresh = new Host;
        fresh.open(bytes);
        auto made = new Prepared[](blocks.length);
        const t = MonoTime.currTime;
        foreach (k, b; blocks)
            cast(void) prepare(fresh.engine, made[k], b, fresh.font);
        const c = us(t);
        cold = c < cold ? c : cold;
        glyphs = fresh.glyphs;
        bytesHeld = 0;
        foreach (ref p; made)
            bytesHeld += p.bytes;
        const l = MonoTime.currTime;
        lines = 0;
        foreach (ref p; made)
            lines += countLines(p, 700);
        const a = us(l);
        relayout = a < relayout ? a : relayout;
    }
    writefln("document: %s bytes, %s paragraphs, %s lines at 700 px, %s glyphs", document.length, blocks.length,
        lines, glyphs);
    writefln("  prepared cold in %.1f ms (%.0f ns per byte); every line counted at a new width in %.0f us", cold / 1000,
        cold * 1000 / document.length, relayout);
    writefln("  held prepared: %.0f KiB; its glyph records at %s bytes: %.0f KiB", bytesHeld / 1024.0,
        MeasuredGlyph.sizeof, glyphs * MeasuredGlyph.sizeof / 1024.0);
}

string text_(int v)
{
    import std.conv : text;

    return text(v);
}
