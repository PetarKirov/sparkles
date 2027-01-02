#!/usr/bin/env dub
/+ dub.sdl:
    name "range_alloc_texture_heap"
    dependency "sparkles:range-alloc" path="../../.."
    targetPath "build"
    dflags "-preview=in" "-preview=dip1000"
    buildType "checked" {
        buildOptions "optimize" "inline" "debugInfo"
    }
+/
/// A texture heap with no GPU: textures placed in a tagless heap, retired at
/// frame numbers, and returned once the "GPU" has finished the frame.
module texture_heap;

import core.stdc.stdio : printf;

import std.stdio : writefln;

import sparkles.range_alloc;

/// The GPU's progress: a timeline semaphore's counter in a real program.
struct Timeline
{
    const(ulong)* finished;
    ulong completed() const @safe pure nothrow @nogc => *finished;
}

/// What a texture needs.
struct TextureDesc
{
    uint width, height;
}

/// Makes and destroys the textures the heap's extents back.
struct TextureSpace
{
    alias Handle = uint;
    private uint made_;

    Requirements requirements(TextureDesc d) @safe pure nothrow @nogc
        => Requirements(size: ulong(d.width) * d.height * 4, alignment: 64 << 10);

    uint place(Extent!Bytes e, TextureDesc d) @safe pure nothrow @nogc => ++made_;

    void release(uint texture, Extent!Bytes e) @safe nothrow
    {
        // A real space destroys its image here. It must not throw.
        (() @trusted => printf("  texture %u destroyed, %zu KiB free again\n", texture, size_t(e.length >> 10)))();
    }
}

void main()
{
    ulong finished; // the last frame the GPU completed
    alias Textures = Bound!(TlsfHeap!Bytes, TextureSpace);
    auto textures = Retiring!(Textures, Timeline)(
        Textures(
            TlsfHeap!Bytes(base: 0, capacity: 64UL << 20, maxAllocations: 1024, granule: 64 << 10),
            TextureSpace()),
        Timeline(&finished));

    auto albedo = textures.allocate(TextureDesc(2048, 2048));
    auto shadow = textures.allocate(TextureDesc(1024, 1024));
    writefln("albedo: texture %s at %s KiB", albedo.handle, albedo.extent.offset >> 10);
    writefln("shadow: texture %s at %s KiB", shadow.handle, shadow.extent.offset >> 10);

    // Frame 7 is the last to sample `albedo`; the GPU is at frame 5.
    finished = 5;
    textures.deallocate(albedo, at: 7);
    textures.collect();
    writefln("frame 5: %s waiting", textures.pending);

    finished = 7;
    textures.collect();
    writefln("frame 7: %s waiting", textures.pending);

    // The same space again: a user on another queue must wait for frame 7.
    auto next = textures.allocate(TextureDesc(2048, 2048));
    writefln("next: texture %s at %s KiB, last used in frame %s", next.handle, next.extent.offset >> 10,
        textures.lastUsePoint);
}
