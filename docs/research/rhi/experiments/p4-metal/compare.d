#!/usr/bin/env dub
/+ dub.sdl:
    name "p4_compare"
    dependency "sparkles:image" path="../../../../.."
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/**
P4: two directories of reference frames compared frame by frame with P2's
own comparison (`compare` from `../p2-painter/src/pixels.d`, copied: a
single-file package cannot name another source file), one line per frame in
`p2-painter`'s format. Used to set the Metal painter's differences from the
lavapipe references beside those of the canvas itself on MoltenVK: if the
two canvases differ as much, the difference is the GPU's, not the RHI's.

    dub run --single compare.d -- ../p2-painter/out-mvk ../p2-painter/out-lvp [NAME…]
*/
module p4_compare;

import std.algorithm : filter, map, max, sort;
import std.array : array;
import std.file : dirEntries, exists, isDir, read, SpanMode;
import std.format : format;
import std.path : baseName, buildPath;
import std.stdio : writefln;

import sparkles.image.png : decodePngAlloc;

struct Rgba
{
    uint width, height;
    const(ubyte)[] pixels;
}

Rgba loadPng(string path)
{
    auto d = decodePngAlloc(cast(const(ubyte)[]) read(path));
    if (d.hasError)
        throw new Exception("cannot decode " ~ path);
    return Rgba(d.value.width, d.value.height, d.value.rgba);
}

/// `compare` and `Diff.toString` of `pixels.d`, condensed, with the count of
/// differing pixels added.
string compare(in Rgba a, in Rgba b)
{
    if (a.width != b.width || a.height != b.height)
        return "different sizes";
    const size_t pixels = size_t(a.width) * a.height;
    size_t exact, over1, over8;
    uint maxDelta, firstX, firstY;
    bool first = true;
    foreach (i; 0 .. pixels)
    {
        uint m;
        foreach (c; 0 .. 4)
        {
            const x = a.pixels[i * 4 + c], y = b.pixels[i * 4 + c];
            m = max(m, x > y ? x - y : y - x);
        }
        if (m == 0)
            ++exact;
        else if (first)
        {
            first = false;
            firstX = cast(uint)(i % a.width);
            firstY = cast(uint)(i / a.width);
        }
        if (m > 1) ++over1;
        if (m > 8) ++over8;
        maxDelta = max(maxDelta, m);
    }
    return format("%.4f%% exact, max Δ %s, %s px Δ>1, %s px Δ>8%s", 100.0 * exact / pixels, maxDelta, over1, over8,
        exact == pixels ? "" : format(" (first at %s,%s; %s of %s px differ)", firstX, firstY, pixels - exact, pixels));
}

void main(string[] args)
{
    const a = args[1], b = args[2];
    auto names = args.length > 3 ? args[3 .. $]
        : dirEntries(a, SpanMode.shallow).filter!(e => e.isDir).map!(e => e.name.baseName).array.sort.array;
    foreach (name; names)
    {
        auto frames = dirEntries(buildPath(a, name), "f*.png", SpanMode.shallow)
            .map!(e => e.name.baseName).filter!(f => f.length == 8).array.sort.array;
        foreach (frame; frames)
        {
            const other = buildPath(b, name, frame);
            if (!other.exists)
                continue;
            writefln("%s/%s: %s", name, frame[0 .. 4], compare(loadPng(buildPath(a, name, frame)), loadPng(other)));
        }
    }
}
