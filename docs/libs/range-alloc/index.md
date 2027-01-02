# `sparkles:range-alloc`

`sparkles:range-alloc` holds [range allocators](../../glossary.md#range-allocator):
allocators for space the CPU never touches. A GPU heap, a texture heap, a
descriptor heap or a region of a file each need something that decides where
an allocation goes and takes it back later. These allocators keep the protocol
of `std.experimental.allocator` and change what is handed out: an
[extent](../../glossary.md#extent), an offset and a length, instead of
`void[]`. Their books live in host memory.

- **Building blocks** decide where an extent goes: `BumpRange`,
  `BitmapBlocks`, `OffsetHeap` and the general-purpose `TlsfHeap`.
- **Combinators** make one allocator of several: `Segregator`,
  `FallbackAllocator`, `StatsCollector`, `AllocatorList` and `FrameRing`.
- **`Bound`** turns extents into objects, and **`Retiring`** defers each free
  until the GPU has passed a point on a timeline.

The package depends on Phobos alone and knows no graphics interface.

## Documentation

- [Tutorial: a texture heap without a GPU](./tutorial/getting-started.md)
- [How to choose and combine allocators](./how-to/compose-allocators.md)
- [Reference: the protocol, the allocators and their capabilities](./reference/api.md)
- [Explanation: extents, retirement and marks](./explanation/design.md)

The [range allocator specification](../../specs/rhi/range-alloc.md) is
normative.
