---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-19
---

# `sparkles:rhi` — Specification

## Abstract

`sparkles:rhi` is the layer through which Sparkles programs use a GPU. It gives
a program GPU memory addressed by plain pointers, one table of texture and
sampler descriptors indexed by integers, pipelines that read everything through
a single root pointer per draw, global barriers, and timelines. It targets
Vulkan 1.4 with descriptor heaps and device-address commands (emulating the
heaps where a driver lacks them) and Metal 4, and leaves out the object graphs,
resource states and binding models of earlier APIs. Device loss is an ordinary
error value, and a debug mode checks the program's synchronization against what
each shader reads and writes, which the standard validation layers cannot see.

## Introduction

A program that draws with a GPU talks to it through a render hardware
interface (RHI): a layer that hides the differences between Vulkan, Metal and
Direct3D behind one API. Sparkles draws its interface, its terminal, its text
laboratory and its images on the GPU, on Linux, macOS and Android. Each of
those [painters](../../glossary.md#painter) — the code that turns a frame's
drawing calls into GPU work — needs the same few things: memory the CPU fills
and the GPU reads, textures it can address, pipelines, ordering between
passes, and a way to know when the GPU is done with something.

Most RHIs were designed for GPUs that bound resources through slots and
tracked the state of each image, so their APIs carry resource objects,
descriptor sets, per-resource barriers and layout transitions. GPUs that
support buffer device addresses, descriptor heaps and a general image layout
need none of them: every resource is memory with an address, every texture
is an index into one table, and barriers order stages rather than resources.
Sebastian Aaltonen's [No Graphics API](../../research/rhi/no-graphics-api/index.md)
proposes an API in that shape, and its C++ prototype runs on Vulkan and on
Metal 4. The [RHI research catalog](../../research/rhi/index.md) surveys the
alternatives and recommends that shape for Sparkles.

This library is a D implementation of that model, refined by prototypes that
ran it on Sparkles' own workloads. Memory comes from GPU heaps and is
addressed by GPU pointers. Every draw or dispatch receives one 8-byte
[root](../../glossary.md#root-pointer): a pointer to a struct the program
lays out, through which the shader reaches everything else. Textures and
samplers are slots in [descriptor heaps](../../glossary.md#descriptor-heap).
Synchronization is a global barrier that names which pipeline stages, and
which kinds of memory access in them, must finish before which others begin,
plus [timeline points](../../glossary.md#timeline-point) between submissions
and the CPU. Images keep one layout for every use, so no barrier changes a
layout. Heap space is subdivided by [range allocators](./range-alloc.md),
and a retiring layer returns space to them only once the GPU has finished
with it, naming the waits a submission on another queue needs before it
reuses that space. Everything the model omits — resource tracking, implicit
synchronization, automatic lifetime — is the program's or a utility's, and
the [debug mode](./debug.md) checks it.

The library's scope is the GPU-facing half of the Sparkles [UI backend
seam](../../glossary.md#ui-backend-seam): the device, memory, descriptors,
pipelines, commands, synchronization, submission, presentation to a window
and device loss. Drawing — what a quad record is, how text becomes glyphs,
which clips exist — belongs to the painters above it and to the seam; the RHI
knows nothing about widgets. Windows belong to `sparkles:wsi`, and the Vulkan
swapchain mechanics to `sparkles:vulkan-wsi`, which the presenter uses.
Shaders are compiled outside the library, by Slang or by `sparkles:shaders`;
the RHI specifies only the binary interface they meet.

Two [backends](./backends.md) implement the API along three paths: Vulkan with
descriptor heaps; the same Vulkan backend emulating the heaps through descriptor
indexing where a Vulkan 1.4 driver lacks them (KosmicKrisp on macOS); and native
Metal 4. The API is the same on all three, but the shader binary is not: each
path has its own binary interface, so a program ships one set of shader binaries
per path and picks them by the path the device reports. Presentation is
specified for Vulkan; presenting through Metal 4 is an open question
([Q8](./decisions.md#q8-presenting-on-metal-4)). Older devices and layers —
Vulkan 1.1 phones, MoltenVK — are out of scope until the owner decides otherwise
([Q3](./decisions.md#q3-an-older-device-tier)). Direct3D 12 and WebGPU are out
of scope.

Section 1 lists the terms and section 2 the contract at a glance. Section 3
draws the library boundaries. The requirements live on topic pages:
[memory](./memory.md), [descriptors](./descriptors.md),
[pipelines and shaders](./pipelines.md), [commands and
synchronization](./commands.md), [submission, timelines and device
loss](./submission.md), [presentation](./presentation.md),
[backends](./backends.md), the [debug mode](./debug.md) and the [range
allocators](./range-alloc.md) that manage heap space. Section 4 holds the
requirements that span them. [`testing.md`](./testing.md) names each oracle
and holds the evidence ledger, [`PLAN.md`](./PLAN.md) orders delivery, and
[`decisions.md`](./decisions.md) records the choices and the open questions.

## 1. Terminology

The terms this specification coins, or narrows, are defined once in the
[glossary](../../glossary.md):

<GlossaryList owner="sparkles:rhi" />

Vulkan and Metal terms keep their meaning in the [Vulkan
specification](https://registry.khronos.org/vulkan/specs/latest/html/vkspec.html)
and Apple's [Metal documentation](https://developer.apple.com/documentation/metal).
A _backend_ is one implementation of the API over one native API, and a
_path_ is one binding model of a backend: the Vulkan backend has a heap path
and an emulated path, the Metal backend one path. A _programmer error_ is a
use the contract forbids; the library need not detect it outside the debug
mode, and its effect is undefined.

## 2. The contract at a glance

1. **Memory is addresses.** A GPU heap is a range of GPU virtual addresses,
   and a `cpuVisible` heap is also a CPU pointer to the same bytes. Buffers
   do not exist as objects; a range is a pointer and a length.
2. **One root per draw.** A draw or dispatch passes one pointer to root data.
   The shader reaches every other buffer through pointers in the root, and
   every texture and sampler through indices into the bound descriptor heaps.
3. **Barriers name stages and accesses, never resources.** A barrier orders
   all prior work in its source scope against all later work in its
   destination scope. Images never change layout.
4. **Timelines are the only cross-queue and CPU synchronization.** A
   submission waits for timeline points and signals its
   [completion point](../../glossary.md#completion-point). Each timeline
   belongs to one queue, so a reached value proves every earlier signal on it
   complete; on one queue a barrier also orders against earlier submissions.
   The CPU learns that GPU work is done only by waiting for or querying a
   timeline point, and what it learns orders no GPU work.
5. **Destruction is immediate; deferral is the caller's.** Destroying an
   object that recorded or executing work still uses is a programmer error.
   Retirement at timeline points is a utility above the core. Nothing the GPU
   may still touch is freed without proof: an observed point, or a drain
   established after a loss.
6. **Errors are values.** Every operation that can fail returns an error
   value, a null handle or an empty aggregate. Device loss is one such value,
   it is sticky, and it never throws.
7. **One host API on every path; one shader binary per path.** The host
   calls, their arguments and their results are the same on every backend
   and path. A rule a path cannot provide natively is emulated or becomes a
   limit every path reports. Shader binaries differ per path
   ([RHP1](./pipelines.md#_1-shader-binaries)); a program that supplies the
   binaries for the reported path and is correct by the reported capabilities
   is correct on every path.
8. **Correct synchronization is checkable.** The debug mode checks every
   submission against barriers, timeline waits, the accesses each pipeline
   declares and the host accesses the program announces, and says where
   those events leave its view incomplete.

## 3. Library boundaries

```text
     painters (sparkles:ui-vulkan's successor, sparkles:image, text-lab …)
                         │ uses
                         ▼
     sparkles:rhi  ── presenter ──►  sparkles:vulkan-wsi ──► sparkles:wsi
          │ uses                                  (swapchain, surfaces) (windows)
          ▼
     sparkles:range-alloc (heap space, texture placement, descriptor slots)
```

Arrows point from a package to the package it depends on. The range
allocators depend on Phobos alone and know nothing of the RHI; the RHI
supplies the few adapters that turn an extent into a texture or a slot
([range allocators](./range-alloc.md)). The allocators form a package of
their own, `sparkles:range-alloc`
([RHI-D8](./decisions.md#rhi-d8-the-range-allocators-are-the-package-sparkles-range-alloc)).

The presenter is part of this library but depends on the window system, and
the core does not depend on the presenter, so a headless program links no
window code.

Painters own their records, their batching, their glyph atlases and their
image caches. `sparkles:image` is a co-designed consumer: its GPU path needs
chaining on the GPU without host waits, a [join](../../glossary.md#join) on
cancellation that never forgets a submission, device loss as a value, and
memory imported without a copy. The first three are requirements here
([submission](./submission.md)); the last is
[open question Q6](./decisions.md#q6-importing-caller-memory).

## 4. Requirements that span the topics

**RHG1: Errors are values.** Every operation that can fail **must** report
the failure as a `GpuError` value, a null handle or an empty aggregate, and
**must not** throw or abort. Recording and submission **must** be
`nothrow @nogc`. Detail beyond the value **may** go to the diagnostic
callback.

**RHG2: Diagnostics.** The diagnostic callback **must** be called
synchronously on the thread whose call failed, with a message valid only for
the duration of the callback, and the callback **must not** call back into
the library. It runs inside the failing call, possibly while one of the
library's locks is held, and **must not** suspend its fiber, nor wait
for anything another fiber of its own thread provides, which could run
only if the callback suspended (RHI-D97). While the failing call is
pinned, as a call that may wait through `sparkles.base.sync` or runs the
program's completions and abandonments is (RHG3, RHI-D90, RHI-D97), the
callback also **must not** wait on a `Condition`, and a suspension or a
`Condition` wait is a programming error, which builds with assertions detect
([SYK9](../base/sync/SPEC.md#_4-parkers), RHI-D96); a wait for another
fiber of its thread blocks that thread and is not detected. The callback
adds no pin of its own (RHI-D97), so in a call that is not pinned, such
as a recording call, a suspension is still forbidden but not detected.

**RHG3: External synchronization.** Each queue and each command pool,
including the recording of its command buffers, **must** be used by one
thread at a time; different queues and pools **may** be used concurrently.
Creating and destroying distinct objects, queries and timeline
waits **may** run concurrently on one device; a query or wait may mark the
device lost, and raises the maximum of the timeline's attempted observations
([RHQ14](./submission.md#_1-queues-and-submissions)), which are also safe
concurrently. Waiting for the device to idle,
releasing parked presenter state
([RHW7](./presentation.md#requirements)) and destroying the device **must**
have exclusive access: they are quiesced operations, and the program
stops its other threads' use of the device first, so that no other call on
the device, a recording call included, is in progress; a command buffer
left open between recording calls is no such call. The library **must not**
take a lock on the recording path.

A presenter, a retire queue and the diagnostic callback's configuration
**must** each be used by one thread at a time. On a device with presentation
enabled, queue zero **may** be used by several threads at once: the library
serializes its submissions and presents there with a lock held from a
call's reservations to its publication, and never while a presenter waits
for an image; a queue reserved for presents has a lock of its own
([RHW6](./presentation.md#requirements)). Each lock the library takes,
these two and the emulated path's descriptor lock
([RHB9](./backends.md#_2-vulkan-with-emulated-heaps)), **must** be
`sparkles.base.sync`'s `Mutex`
([SYM1–SYM10](../base/sync/primitives.md#_3-mutex)), held through a
`Guarded!T` where the data it guards is contained, or declares itself
contained ([SYG1, SYG3](../base/sync/primitives.md#_5-guarded-data)),
and bare where that data holds a mutable indirection and declares no
containment, as a native queue handle, the retire queue or RHB9's view
tables may; a wait for one
that counts against a timeout
([RHW2](./presentation.md#requirements)) **must** use its deadline form
(SYM3), except when the time the timeout leaves exceeds the room left on
the clock (`MonoTime`), its range less its reading, which the check
compares before adding the two, so that no sum wraps: that wait **must**
use the form without a deadline, so the longest timeout (`Duration.max`)
waits and never returns `timeout` at once, and it counts as requesting
what the timeout leaves, and leaves what remains of the timeout when it returns
(RHI-D93, RHI-D99). Every call that may take one of these three
locks **must** pin its caller
([SYK9](../base/sync/SPEC.md#_4-parkers)) for the whole call, so that a
wait for a lock blocks the thread as a native wait does and no other fiber
of that thread runs meanwhile; so **must** every call that runs the
program's completions and abandonments, a collection, a join and
`releaseAfterDrain`
([RHQ10–RHQ12](./submission.md#_3-retiring-and-joining), RHI-D97). One
thread at a time is then also one call at a time, and a call in progress,
the program code it runs included, is never a suspended fiber, so the
quiesced operations above need no rule for fibers (RHI-D90, RHI-D97).
The library waits through `sparkles.base.sync` only for these locks; a
call that waits through any other of its primitives **must** pin its
caller in the same way, and no pinned call waits on a `Condition`, which
a pin other than its lock's forbids (SYK9). Every other wait the library makes
is native and
blocks the thread, and the program code a call runs adds no suspension
point: RHQ10 forbids a completion or an abandonment to suspend its fiber,
and RHG2 the diagnostic callback (RHI-D97).
Queue zero's lock serializes submissions but does not order the timeline values that
several threads took before submitting: a program that signals one
timeline from several threads **must** order taking a value and
submitting it, or give each thread a timeline of its own, so that each
submission signals a greater value
([RHQ3](./submission.md#_1-queues-and-submissions), RHI-D95).

_Rationale:_ Painters record in parallel from per-thread pools. A hidden lock
there would serialize them. The prototypes needed one lock, the
emulated path's descriptor lock ([RHB9](./backends.md#_2-vulkan-with-emulated-heaps)); queue zero's lock and the present queue's (RHI-D36, RHI-D43) are on the submission path, not the recording one. Taking the locks from `sparkles.base.sync`
([RHI-D89](./decisions.md#rhi-d89-locks-atomics-and-waits-come-from-sparkles-base-sync))
means the RHI writes no lock and no timed lock wait of its own. Their
waits park through the caller's parker, which on a fiber would suspend it
and let a second call of the same thread enter a presenter; pinning keeps
lock waits blocking, as native waits are, until
[Q11](./decisions.md#q11-waiting-from-a-fiber) decides fiber-aware
waiting for both
([RHI-D90](./decisions.md#rhi-d90-the-library-pins-its-caller-for-any-call-that-may-take-a-lock)).

**RHG4: Immediate destruction.** Destroying a heap, texture, view, pipeline,
depth-stencil state, descriptor heap, timeline or command pool **must**
release it at once. Destroying an object while a pending submission or a
recorded command buffer not yet discarded still uses it, or before the
objects made from it (views before their texture, textures before their
texture heap), is a programmer error. On a lost device pending and
recorded uses no longer forbid it, and the native release waits for the
drain ([RHQ8](./submission.md#_2-device-loss)), but the order of
destruction still holds; the host-side state still
outlives every call in progress on the object
([RHQ16](./submission.md#_2-device-loss)). Every object made from a device,
command pools included, **must** be destroyed before the device, on a
lost device too. A live device **must** be destroyed only after all its
submissions have been observed complete, and its destruction waits for
every native semaphore the library still owns
([RHQ4](./submission.md#_1-queues-and-submissions)); a lost one only after
its drain is established, or under quarantine. A presenter whose cleanup cannot be
discharged marks its device lost and quarantined
([RHQ15](./submission.md#_2-device-loss)).

**RHG7: Last use.** An object, a range of a heap or a descriptor slot is in
use by every command buffer that names it in a recorded command, from
recording until the command buffer is discarded
([RHC1](./commands.md#_1-recording)) or its accepted submission is observed
complete; what a command reaches only through root data or a descriptor
slot is in use from the acceptance of the submission that reaches it until
that submission is observed complete ([RHC2](./commands.md#_1-recording)). A
timeline is also in use by every accepted submission that waits for or signals
it until that submission is observed complete, a wait already satisfied
included, and while a retire queue holds a release at one of its points, a
thread waits for it, or a presenter keeps it. Whatever a `submit` names —
its command buffers and their pools, the timelines it waits for and
signals, and their wrappers — is also in use until that call has returned,
even when its point was observed before then
([RHQ16](./submission.md#_2-device-loss)). Freeing or reusing anything
**must** wait until it is in use by nothing: at a point every use happens
before, which across queues is one point per queue that used it, covering
every use on that queue in the submission that signals it or an earlier
one, whatever timeline those signal (RHS5), or the point of a join submission that
waits for them
([RHQ2](./submission.md#_1-queues-and-submissions)). Freeing it, or reusing
it from the host, needs an observation of those points
([RHQ4](./submission.md#_1-queues-and-submissions)). Reusing it on the
device needs a submission ordered after every use as
[RHS5](./commands.md#_2-synchronization) says: on the queue of the uses, by
a barrier; on another queue, by waits for those points, which `desc.waits`
**may** list directly, or for the join's point.

**RHG8: What may allocate.** Recording and submission **must** be `nothrow @nogc`,
and **must not** allocate beyond what pools and queues reserved at
creation or by explicit reservation; a request past the reservation
**must** fail before it commits anything
([RHC11](./commands.md#_1-recording),
[RHQ14](./submission.md#_1-queues-and-submissions)). Object creation and
presenter rebuilds **may** allocate. The debug mode and the native
drivers' own allocations are outside this promise.

_Rationale:_ The D attributes forbid the garbage collector and exceptions,
not `malloc` or a driver's pools. The promise is what the prototypes can
meet now; a bound on every allocation is measured before it is promised.

**RHG5: Capabilities are queried, not assumed.** A device **must** report
its path, its queues, its texture-heap alignment, its copy granularity and
timestamp valid bits for each queue, its timestamp precision, its root
alignment, its largest timeline
step, whether readback memory is cached, its optional formats and features
(mesh shading, 32-bit atomics and `largeIndices` among them) and its limits in one
capability record, and after a loss whether the drain is established. A
capability that a backend cannot measure **must** be reported as absent
rather than with a placeholder value. A program **must
not** size root data by any capability: the root is always one pointer.

_Rationale:_ A push-data size of 256 bytes means nothing on Metal, which has
no push data, and Metal's queues are software queues. A placeholder that
looks like a measurement is worse than none.

**RHG6: Device selection fails with a reason.** Device creation **must**
fail with `unsupported` when no physical device meets the selected backend's
requirements ([backends](./backends.md)), and **must** name each missing
extension or feature of the best candidate to the diagnostic callback.
