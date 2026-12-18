---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Decisions and open questions

## Introduction

[The specification](./SPEC.md) is authoritative for requirements; this page
records why its central choices were made and what is still undecided. A
decision is `accepted` when the owner made it, and `proposed` when it is the
authors' recommendation awaiting the owner. An open question names the
requirements it affects, who resolves it, and the work it blocks.

## Decisions

### RHI-D1: A from-scratch D library in the No Graphics API shape

**State:** accepted (owner, 2026-12-12) · **Revisit when** a target platform
the owner requires cannot run the model even through emulation.

The [research catalog](../../research/rhi/comparison.md) compared adopting an
existing RHI, wrapping one, and writing one. The owner chose a D library in the
shape of Sebastian Aaltonen's No Graphics API, built for Vulkan 1.4 with
descriptor heaps and device-address commands and for Metal 4: GPU pointers,
descriptor heaps, one root per draw, global barriers and timelines. A faithful D
port matched the C++ original's CPU cost per draw, and a painter on it
reproduced Sparkles' own frames exactly.

### RHI-D2: Heap-capable APIs only, until the prototypes have iterated

**State:** accepted (owner, 2026-12-12) · **Revisit:** Q3.

The library targets Vulkan 1.4 with descriptor heaps and device-address
commands, and Metal 4. Support for older devices is decided only after the
library has been iterated on, so no baseline tier constrains the API.

### RHI-D3: Strictly below the UI seam

**State:** accepted (owner, 2026-12-13) · **Revisit when** the seam redesign
assigns the RHI a responsibility above quads and textures.

The RHI owns the GPU-facing half of the UI backend seam and knows nothing of
widgets, glyphs or clips. Painters are its clients. The seam redesign and
the glyph-run representation belong to their own efforts.

### RHI-D4: Presentation is a layer beside the device

**State:** proposed · **Revisit when** a platform's presentation cannot be
joined to a timeline-signalled submission.

The original puts the window in the device description. Its swapchain policy
cannot present on Wayland, a device that owns its window loses it with the
device, and one device cannot serve two windows. A presenter per window,
built on `sparkles:vulkan-wsi`, avoids all three and needs one internal core
hook.

### RHI-D5: Retirement is a utility, not a core behaviour

**State:** proposed · **Revisit when** a painter needs the core to defer a
destruction it cannot express through a retire queue.

The core destroys immediately (RHG4). Deferral lives in the retire queue
(RHQ10) and the retiring allocators (RAL10, RHM10), which share the timeline
as their clock. A core that deferred implicitly would have to track uses,
which the model exists to avoid.

### RHI-D6: Range allocators keep Phobos's protocol, with extents

**State:** accepted (owner, 2026-12-14, the concept) · **Revisit when** a
consumer needs a primitive the protocol cannot express.

The owner asked for allocators in the shape of `std.experimental.allocator`
that subdivide space they cannot touch. The prototype kept every primitive
name and rule, replaced `void[]` by a typed extent, and added only
`available`. Its offset heap placed 1.27 M allocations exactly as the C++
original did, at 1.4–2.4 times its time per operation.

### RHI-D7: Range allocators as fast as the C++ one, and extents without a tag

**State:** accepted (owner, 2026-12-14; it answers Q1) · **Revisit when** a
workload's default heap misses RAL16 and only a tag would close the gap.

The question was whether an extent should carry an opaque tag, the C++
allocator's token, so that a free need not look its range up: in the first
prototype the lookup was most of the gap to the C++ allocator. The owner
answered with a target instead: the range allocators must perform at least
as well as the C++ implementation, by the best algorithm for the workloads
rather than a copy of the C++ design, and with a tag only if no design
without one gets there.

The second prototype round met the target without a tag. Its heap keeps the
C++ size classes, but only free ranges have nodes, and a table with an
entry per granule names the free range that starts or ends there. A free
finds both neighbours from the extent alone. A third round made the two
benchmarks' replay loops do the same work and measured each allocator net
of its own loop. In the latest run (December 17, 2026, after every pass of
review fixes) the heap runs 100.5–136.4 instructions per operation against
the C++ allocator's 107.1–152.9 (6.2–10.8 % fewer), in 6.2–18.3 ns against
8.1–19.9 ns, with the same placements and the same failures; the run of
December 15, when the owner accepted the result, measured the same heap
against 106.5–152.3 (5.6–10.4 % fewer: the C++ empty loop has since compiled
0.5 instructions cheaper). A tagged variant of the first heap, measured
beside it, runs 163–230. RAL15 and RAL16 record the design and the bound.

### RHI-D8: The range allocators are the package `sparkles:range-alloc`

**State:** accepted (owner, 2026-12-14; it answers Q2) · **Revisit when**
the package would need to depend on anything but Phobos.

The allocators become a standalone package, `sparkles:range-alloc`, that
depends on Phobos alone. The algorithms know nothing of the RHI, and
`sparkles:vulkan`'s device-memory allocator needs them without depending on
the RHI; `sparkles:base` holds what most packages need, and these serve
three consumers at most. The RHI supplies the adapters that bind an extent
to a texture or a slot. Until slice R1, the code stays in the prototype.

## Open questions

Q1 and Q2 are decided (RHI-D7, RHI-D8); the numbering of the others is kept.

### Q3: An older-device tier

**Affects:** RHB3–RHB9, RHW5, RHM5. **Resolver:** the owner, after the
library has been iterated on (RHI-D2). **Blocks:** whether R6 also targets
Vulkan 1.1–1.3 devices, such as the Adreno 660, and MoltenVK.

The emulated path shows the API survives without descriptor heaps and
address commands on a Vulkan 1.4 driver. An older tier would also lose
buffer device address guarantees, timeline semaphores or swapchain present
fences on some targets, and each would need its own fallback.

### Q4: A validation layer of our own

**Affects:** RHV1–RHV7. **Resolver:** the owner. **Blocks:** nothing before
R3.

The prototypes found that the Khronos synchronization validation sees 2 of
25 broken variants even with classic commands, and a tracker inside the RHI
sees all 25. The recommendation is the debug mode alone, plus an upstream
issue for the layer's address-command gap. A layer of our own would see
native commands but not the declared shader accesses the debug mode relies
on.

### Q5: Cooperative cancellation

**Affects:** RHQ13, RHM2. **Resolver:** the owner, with `sparkles:image`.
**Blocks:** nothing; cancellation by submission works without it.

A shader that polls a cancel word stopped within 0.1 ms on lavapipe but never
saw the word on RADV, where CPU-visible memory is cached by the GPU. In-shader
cancellation needs a fourth memory type the GPU reads uncached, with its own
visibility rule.

### Q6: Importing caller memory

**Affects:** RHM1, RHQ6, RHQ12. **Resolver:** the owner, with `sparkles:image`.
**Blocks:** the image library's zero-copy path.

RHQ6 makes `waitIdle` on a lost device return only once the driver reports
the device drained, and RHQ8 and RHQ12 free nothing before that. The
evidence is injected loss only. Two cases remain unproven: whether a
driver's report holds after a real hang, and whether memory the program
imported from the host, which it may reuse at once, is safe from a device
that a hang left half reset. Importing host memory without a copy depends
on both.

### Q7: Split barriers and events

**Affects:** RHS1, the debug mode. **Resolver:** the owner. **Blocks:**
nothing; the API is complete without them.

A global barrier serializes independent work. With a short pass A feeding a
pass C, and an unrelated long pass B between them, the best placement of a
global barrier took 4.77 ms on RADV against 2.63 ms with no barrier at all.
A split barrier, signalled after A and waited before C (a `VkEvent` pair),
took 4.56 ms; moving B to a second queue joined by a timeline took 3.05 ms.
The model already has queues and timelines, so the question is whether a
split barrier earns a place in the API on any GPU, which needs a measurement
on hardware other than RDNA 4 and on Metal.

### Q8: Presenting on Metal 4

**Affects:** RHW1–RHW8, RHB14. **Resolver:** the owner, after a Metal
presenter prototype. **Blocks:** making the Metal backend the macOS default
(R7).

No Metal 4 presenter has been specified or built. It would present a
`CAMetalLayer` drawable, which has no swapchain generation, no binary
semaphores and no present fences, and whose drawable count and display
synchronization are layer properties. Whether RHW1–RHW8 hold unchanged, and
what replaces swapchain retirement (RHW5), is open.

### Q9: Present mode and pacing

**Affects:** RHW8. **Resolver:** the owner. **Blocks:** nothing before R5.

FIFO stalled after 7–11 presents on Weston with both lavapipe and RADV,
because the compositor stopped sending frame callbacks, while mailbox ran
every frame. Whether that is Weston's behaviour or the presenter's, which
mode a painter should default to, and whether present wait or frame
callbacks should pace it, need a run on a real compositor session.
