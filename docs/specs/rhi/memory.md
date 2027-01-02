---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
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
virtual addresses, or, on failure, an empty heap that carries the error. For
`cpuVisible` and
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

`cpuVisible` and `readback` memory **must** be coherent with the CPU, so
that the API needs no flush or invalidate and a write is visible at byte
granularity under the rules of [RHS3 and
RHS4](./commands.md#_2-synchronization). `readback` memory **must** be
cached on the CPU wherever the device offers coherent cached memory the GPU
can write, and the capability record **must** say whether it is.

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
lie entirely within one GPU heap of the command buffer's device. A range that
spans two heaps is a programmer error, even when their addresses are adjacent,
and so is one outside every live heap; a range of no bytes lies in none and is
no error. The debug mode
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
occupies, and the capability `textureHeapAlignment` **must** be a multiple of
every alignment it returns for a description the device supports.
`createTexture(device, desc, heap, offset)`
**must** succeed for any offset that is a multiple of the returned alignment
and leaves the texture inside the heap, given memory for the descriptor
itself, and **must** return null for any other offset. A texture heap **must** be
made of memory that every texture description the device accepts can be
bound to; a description whose native memory requirements exclude it
**must** be refused, by `getTextureSizeAlign` with a size and an alignment of
zero and by `createTexture` with null, and never placed. The zeros that
`getTextureSizeAlign` returns for a description the device refuses, for this
or any other reason, are an answer and no failure: a program calls it to ask,
and it **must** report nothing.

**RHM8: First use of a texture.** A texture's contents are undefined after
creation. Before any command reads it, writes any part of it or attaches it to
a render pass, whatever the load operation, the program **must** record
`initializeTexture` for it. A texture fully overwritten by a copy or a clear
first still needs it. The one exception is the texture of a presenter's lease,
which starts initialized ([RHW2](./presentation.md#requirements)).
`initializeTexture` **must** discard the whole texture: it counts as a
`transferWrite`
of every subresource in the `transfer` stage, so it is ordered against
earlier and later accesses like any write (RHS1, RHS5) and publishes
nothing by itself: a later access needs the barrier or wait any transfer
write would, and it leaves every
subresource's content undefined. It **may** be recorded again, discarding
again. In an accepted submission that breaks
[RHC5](./commands.md#_1-recording)'s chain it still initializes the texture,
and its write alone is not counted
([RHI-D272](./decisions.md#rhi-d272-an-initialization-in-a-broken-chain-counts)).
A read of a subresource nothing wrote since the last initialization
returns undefined values; it is not a programmer error.

**RHM9: Aliasing.** A texture **may** be placed over bytes that another
texture used. The new texture's `initializeTexture` **must** be ordered
after every access to the old texture whose placement overlaps it, reads
included, by barriers on the queue that made those accesses, or by
timeline waits from another queue
([RHS1, RHS5](./commands.md#_2-synchronization)); an observation of their
points orders no device work
([RHQ4](./submission.md#_1-queues-and-submissions)). By that initialization
every other initialized texture over some of its bytes is _replaced_, for
good: it and its views **must not** be used again, and it **may** only be
destroyed; a texture to be used again over those bytes is created again, since
nothing reactivates one. Initializing a replaced texture is such a use. It
stays replaced, and takes the bytes all the same: the textures that had them
are replaced too
([RHI-D280](./decisions.md#rhi-d280-a-replaced-texture-stays-so)). A
descriptor slot that named an old view **must not** be read until it is
rewritten, and **may** be rewritten ([RHD8](./descriptors.md#requirements)). Two textures in different texture heaps never overlap.

_Rationale:_ No validation layer and no tested driver noticed either mistake
([P3](../../research/rhi/experiments/p3-sync/README.md#the-hazard-table)),
because RDNA 4 keeps compression metadata coherent in hardware. Other GPUs
do not, so the rule cannot be tested into place; only the debug mode checks
it.

## 3. Retiring space

**RHM10: Placement retires with its users.** The library **must** provide,
over the [range allocators](./range-alloc.md), a texture allocator that
places textures in texture heaps and a slot allocator for descriptor heaps,
whose frees take effect only when a given timeline point has been observed.
Like the retiring allocator they rest on
([RAL10](./range-alloc.md#_3-combinators)), the texture allocator **must**
return with each placement the point, on its one timeline, that a
submission on another queue initializing a texture over those bytes waits
for (RHM9), textures used on several queues retiring at a join's point,
and keep that timeline alive for as long as it exists; a slot is rewritten by the host, which the observation
alone permits (RHD4). Each texture heap it makes, through an allocator
list's factory or otherwise, **must** be a new native heap, or the same bytes
each time for the same index, which nothing else uses between, so the points it returns still cover the
bytes its units name when a heap is made again
([RAL12](./range-alloc.md#_3-combinators)).
A texture and the slots that name it, given as a list, **must** be freeable
together at one point, by one call that defers every one of the frees or none
([RHQ10](./submission.md#_3-retiring-and-joining)). A texture's free **must**
take with it every render view of the texture that still exists, the program's
included: once that call has succeeded they are the allocator's, which
destroys them
before the texture, whenever it destroys the texture, and the program **must
not** record with them or destroy them. A view the program has destroyed
before the call is not its concern
([RHI-D129](./decisions.md#rhi-d129-a-texture-s-free-takes-its-views)). Their
clock
**must** report a point of a lost device as not reached until the device's
drain is established, and every point as reached once it is, so that the
deferred frees run at the drain: the allocators' completion calls
`collect` ([RAL10](./range-alloc.md#_3-combinators)), which destroys each
queued texture's views, then the texture, and the textures before their heaps
(RHG4), and a free retired after the drain takes effect at once. A free called
between the observation of the loss and the drain is refused like any
retirement (RHQ10), everything staying the caller's, and **may** be called
again after the drain. Under quarantine the allocators' abandonment
(RHQ10, RHQ15) calls `abandonAll`, so no extent returns to its parent, and
the texture space's abandon hook destroys the host-side state of each queued
texture's views and then of the texture. Both the texture space and the slot
space **must** define an abandon hook; the slot space's does nothing beyond
letting the entry be dropped.

_Rationale:_ A painter that remakes an atlas page or evicts a cached image
must not reuse its bytes or its slot while a submitted frame may still read
them. Without a shared rule each painter either leaks, by never freeing,
or races, by freeing too early.
