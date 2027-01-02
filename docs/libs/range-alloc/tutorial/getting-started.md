# A texture heap without a GPU

This tutorial builds the allocator behind a texture heap: it places textures,
frees them once the GPU is done with them, and reuses their space. A counter
stands in for the GPU, so it runs anywhere.

Add `sparkles:range-alloc` as a DUB dependency. Start with a heap of 64 MiB
that hands out space in granules of 64 KiB, to at most 1024 textures at once:

```d
import sparkles.range_alloc;

auto heap = TlsfHeap!Bytes(base: 0, capacity: 64UL << 20, maxAllocations: 1024, granule: 64 << 10);
Extent!Bytes e = heap.allocate(100_000);
assert(e.offset == 0 && e.length == 100_000); // an offset and a length, no pointer
assert(!heap.allocate(128UL << 20));          // too large: the empty extent is false
assert(heap.deallocate(e));
assert(!heap.deallocate(e));                  // a second free is refused
```

## Make textures, not extents

An extent is only a number. A _space_ makes something of it: it says what a
description needs, makes the object at the extent it is given, and destroys it
when the extent is freed.

```d
struct TextureSpace
{
    alias Handle = uint;
    Requirements requirements(TextureDesc d) => Requirements(size: d.width * d.height * 4, alignment: 64 << 10);
    uint place(Extent!Bytes e, TextureDesc d) => device.createPlacedTexture(d, e.offset);
    void release(uint texture, Extent!Bytes e) nothrow => device.destroyTexture(texture);
}

auto textures = Bound!(TlsfHeap!Bytes, TextureSpace)(heap.move, TextureSpace());
auto albedo = textures.allocate(TextureDesc(2048, 2048));
// albedo.extent, albedo.handle
```

## Free a texture the GPU still reads

The GPU may read a texture for several frames after the program drops it.
`Retiring` takes a clock, any type with `ulong completed()`, and a point for
each free:

```d
auto retiring = Retiring!(Textures, Timeline)(textures.move, Timeline(&finished));
retiring.deallocate(albedo, at: 7); // frame 7 is the last that samples it
retiring.collect();                 // frees what the clock has passed
```

## Run it

[`texture-heap.d`](../../../../libs/range-alloc/examples/texture-heap.d)
puts the three together:

```bash
./libs/range-alloc/examples/texture-heap.d
```

```ansi
albedo: texture 1 at 0 KiB
shadow: texture 2 at 16384 KiB
frame 5: 1 waiting
  texture 1 destroyed, 16384 KiB free again
frame 7: 0 waiting
next: texture 3 at 0 KiB, last used in frame 7
```

The last line names the frame that used the space last. A user on the same
queue has nothing to wait for. A user on another queue waits for that frame
before it touches the texture.

Next, [choose and combine allocators](../how-to/compose-allocators.md) for
your own resources, or read [why a retiring allocator refuses some
parents](../explanation/design.md#two-retiring-allocators-never-share-a-parent).
