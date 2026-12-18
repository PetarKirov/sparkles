---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Memory, pointers and textures

## Introduction

Every byte a shader reads comes from a [GPU heap](../../glossary.md#gpu-heap):
a range of GPU virtual addresses the program allocates in one call and
divides as it likes. There are no buffer objects. A heap that the CPU can
write is also mapped, so the program writes a struct on the CPU and passes
the matching GPU pointer to a draw. Textures are the exception, because GPUs
tile and compress them: they are placed at offsets inside a
[texture heap](../../glossary.md#texture-heap), which the CPU never maps.

This page states what each kind of memory guarantees, the rules for ranges,
and how textures are placed and first used. Which offsets to use is not the
library's decision: the program places its data, usually through the
[range allocators](./range-alloc.md). Synchronization of the memory lives in
[commands and synchronization](./commands.md#_2-synchronization).

## 1. GPU heaps

**RHM1: GPU heap allocation.** `createGpuHeap(device, size, memoryType)`
**must** return a heap whose GPU range is `size` bytes of contiguous GPU
virtual addresses, or an empty heap on failure. For `cpuVisible` and
`readback` memory, the heap's CPU pointer **must** address the same `size`
bytes; for `gpuOnly` memory it **must** be null. Every GPU address in the
range **must** be usable by any pipeline and any command of the device
without further binding.

**RHM2: Memory types.** The three memory types **must** behave as follows:

| Type         | CPU access            | Intended use                                                            |
| ------------ | --------------------- | ----------------------------------------------------------------------- |
| `cpuVisible` | write; reads are slow | data the CPU writes and the GPU reads: roots, instance records, staging |
| `gpuOnly`    | none                  | data only the GPU reads and writes                                      |
| `readback`   | read, cached          | data the GPU writes and the CPU reads                                   |

`readback` memory **must** be cached on the CPU, so that reading it back
costs no more than reading ordinary memory.

_Rationale:_ A discrete GPU's driver may offer no memory that is both
device-local and CPU-cached. Readback then lands in write-combined video
memory, where a plain CPU read took about a microsecond per word on RADV,
and checking 4 MiB took a second. Cached system memory, written by the GPU
over the bus, is what readback is for.

**RHM3: Copies alias.** A `GpuHeap` value **may** be copied; every copy
names the same allocation. Exactly one copy, unchanged, **must** be passed to
`destroyGpuHeap`, once.

**RHM4: Ranges lie within one heap.** A GPU range passed to a command — a
copy's source or destination, an index range, indirect arguments — **must**
lie entirely within one GPU heap. A range that spans two heaps is a
programmer error, even when their addresses are adjacent. The debug mode
**must** report it ([RHV4](./debug.md#_2-what-the-debug-mode-checks)).

_Rationale:_ Metal's copy commands and Vulkan without address commands
resolve a range to one native buffer and an offset.

**RHM5: Live heap limit.** A backend that resolves ranges to native buffers
**must** report the number of GPU heaps it can have alive at once as a
capability, and creating one more **must** fail with `outOfMemory` and leave
existing heaps intact. A backend without such a limit **must** report none.

_Rationale:_ The Metal backend and Vulkan's emulated path keep a table of 64
heaps. A program correct by Vulkan's limits otherwise fails on Metal at the
65th heap, by an assertion.

## 2. Texture heaps and placement

**RHM6: Texture heaps.** `createTextureHeap(device, size)` **must** return a
heap of `size` bytes that textures can be placed in, or an empty heap. The
CPU **must not** be able to address it.

**RHM7: Size and alignment.** `getTextureSizeAlign(device, desc)` **must**
return the bytes and the alignment that a texture of that description
occupies, and the capability `textureHeapAlignment` **must** be a multiple
of every alignment it returns. `createTexture(device, desc, heap, offset)`
**must** succeed for any offset that is a multiple of the returned alignment
and leaves the texture inside the heap, given memory for the descriptor
itself, and **must** return null for any other offset.

**RHM8: First use of a texture.** A texture's contents are undefined after
creation. Before any command reads it, writes it partially or renders into it
with `LoadOp.load`, the program **must** record `initializeTexture` for it.
A texture fully overwritten by a copy or a clear first still needs it.

**RHM9: Aliasing.** A texture **may** be placed over bytes that another
texture used. Before the new texture's `initializeTexture`, the program
**must** order every write to the old texture before it with a barrier, and
**must** have stopped using the old texture.

_Rationale:_ No validation layer and no tested driver noticed either mistake
([P3](../../research/rhi/experiments/p3-sync/README.md#the-hazard-table)),
because RDNA 4 keeps compression metadata coherent in hardware. Other GPUs
do not, so the rule cannot be tested into place; only the debug mode checks
it.

## 3. Retiring space

**RHM10: Placement retires with its users.** The library **must** provide,
over the [range allocators](./range-alloc.md), a texture allocator that
places textures in texture heaps and a slot allocator for descriptor heaps,
whose frees take effect only when a given timeline point has been reached. A
texture and the slot that names it **must** be freeable together at one
point.

_Rationale:_ A painter that remakes an atlas page or evicts a cached image
must not reuse its bytes or its slot while a submitted frame may still read
them. Without a shared rule each painter either leaks, by never freeing,
or races, by freeing too early.
