---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Descriptor heaps

## Introduction

A shader names a texture or a sampler by a 32-bit index into a
[descriptor heap](../../glossary.md#descriptor-heap): an array of opaque
descriptors that the CPU writes and the GPU reads. There is one texture heap
and one sampler heap per command buffer at a time, and nothing else to bind.
A program puts a texture's index in its root data or in a record, and the
shader looks it up.

Descriptors are written by the CPU, immediately, outside any command buffer.
That makes a descriptor slot shared state between the CPU and the GPU work in
flight, and most of this page is about that. The size and layout of a
descriptor are the backend's; the program sees only indices.

## Requirements

**RHD1: Heaps of slots.** `createTextureDescriptorHeap(device, capacity)`
and `createSamplerDescriptorHeap(device, capacity)` **must** return a heap of
`capacity` slots, indexed from zero, or null. A slot's contents are
undefined until it is written.

**RHD2: Writes and copies.** Writing a texture or sampler descriptor to a
slot, and copying a range of slots between heaps of one kind, **must** take
effect on the CPU timeline before the call returns. Copies **must** behave
as if the source range were read completely before the destination is
written, so overlapping ranges copy correctly.

**RHD3: Failed writes are reported.** A write that cannot be performed — the
backend could not create the view or sampler it needs — **must** report the
failure to its caller and leave the slot's previous contents in place:
`outOfMemory` for want of memory or past the driver's limit on views or
samplers, and for any other native failure what
[RHQ14](./submission.md#_1-queues-and-submissions) maps it to.

_Rationale:_ The emulated backend creates a native view per write, which can
fail for lack of memory or past the driver's sampler limit. A write that
reports failure only to the diagnostic callback leaves the program drawing a
stale texture without knowing it.

**RHD4: Slots in flight.** A slot that accepted work may read **must not**
be written, copied over or freed from the moment that submission is
accepted until its completion point is observed
([RHQ4](./submission.md#_1-queues-and-submissions)). A slot that only a
recorded, not yet submitted, command buffer may read **may** be written; the
write **must** happen before the `submit` call on the host (RHC2). The
view a slot holds at the `submit` call, and its texture, **must** stay alive
until the submission is observed complete; a view the slot held only
before that **may** be destroyed (RHC2).

**RHD5: Concurrent updates.** Writes and copies **may** run concurrently on
different threads only if their destination slots are disjoint and no
thread writes a slot that another is copying from. Several threads **may**
copy from the same source slots at once. Whatever a backend keeps per slot
— the emulated path's native views and their reference counts — **must**
stay correct under every such schedule.

_Rationale:_ The emulated path keeps one native view per written slot and
counts the slots that share it. Counting a copy outside its lock lets two
copies of one source lose an increment, and the view is then destroyed
while a slot still names it.

**RHD8: Slot kinds and invalidation.** A texture slot **must** take its kind —
sampled or storage — its view type and its format from its last successful
write, and a copy **must** carry them with the descriptor. A shader
**must** use a slot only as that kind: sampling a slot last written as
storage, or reading or writing as storage one last written as sampled, is a
programmer error even when the texture has both usages, and a backend need
keep only the view of the slot's kind. A sampled write **must** name a view
of a texture with sampled usage, and a storage write one with storage usage,
of an aspect and, where it names one, a compatible format that the texture
allows. A view's slices are array layers, of which a 3D texture has one. A
count of levels or slices of zero takes what remains from the base, one level
in a storage slot. A storage slot holds one mip level. A view of a cube or of
a cube array, sampled or storage, holds whole cubes of the texture: its base
slice and its count of slices, zero taken as what remains, **must** both be
multiples of six
([RHI-D265](./decisions.md#rhi-d265-a-cube-s-view-starts-at-a-cube)). A write
that breaks one of these rules is refused with `invalidArgument` (RHG1), and a
failed write leaves the kind with the previous contents (RHD3). Destroying a
texture, or initializing
a texture over its placement (RHM9), **must** be treated as invalidating
every slot that holds one of its views: each such slot **must** be written
again before any later submission reads it.

_Rationale:_ The emulated path keeps a sampled and a storage binding per
slot and updates only the one a write selects, so a slot rewritten from
sampled to storage still holds its old sampled view, possibly of a
destroyed texture. Typing the slot by its last write keeps one view per
slot on every path.

**RHD6: Binding.** `setTextureDescriptorHeap` and `setSamplerDescriptorHeap`
**must** make a heap the one that later draws and dispatches of the command
buffer index, until another heap of the same kind is set or the command
buffer ends.

**RHD7: Indices past a heap.** A shader that reads a slot at or past its
heap's capacity, or a slot never written, or any slot while no heap of its
kind is set, commits a programmer error. The
debug mode **must** report it when the slot index reaches the GPU through a
declared access ([RHV4](./debug.md#_2-what-the-debug-mode-checks)).

_Rationale:_ Under the emulated heaps, an index past one heap reads the next
heap's slots and returns plausible data; the validation layer's GPU-assisted
mode did not report it. The heap path reads undefined descriptors instead.
Both are silent without the debug mode.
