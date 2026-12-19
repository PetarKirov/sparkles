---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-19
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
failure to its caller and leave the slot's previous contents in place.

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

**RHD8: Slot kinds and invalidation.** A slot a shader samples **must**
hold a view of a texture with sampled usage, and a slot it reads or writes
as storage a view with storage usage. Destroying a texture, or initializing
a texture over its placement (RHM9), **must** be treated as invalidating
every slot that holds one of its views: each such slot **must** be written
again before any later submission reads it.

**RHD6: Binding.** `setTextureDescriptorHeap` and `setSamplerDescriptorHeap`
**must** make a heap the one that later draws and dispatches of the command
buffer index, until another heap of the same kind is set or the command
buffer ends.

**RHD7: Indices past a heap.** A shader that reads a slot at or past its
heap's capacity, or a slot never written, commits a programmer error. The
debug mode **must** report it when the slot index reaches the GPU through a
declared access ([RHV4](./debug.md#_2-what-the-debug-mode-checks)).

_Rationale:_ Under the emulated heaps, an index past one heap reads the next
heap's slots and returns plausible data; the validation layer's GPU-assisted
mode did not report it. The heap path reads undefined descriptors instead.
Both are silent without the debug mode.
