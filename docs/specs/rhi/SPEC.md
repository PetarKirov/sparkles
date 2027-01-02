---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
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
per path and picks them by the path the device reports. Presentation is one
contract on all three, over a swapchain or a Metal layer; macOS still defaults
to the Vulkan backend until the Metal presenter has passed a run on a visible
screen
([RHI-D125](./decisions.md#rhi-d125-a-visible-run-gates-the-macos-default)).
Older devices and layers —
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
requirements that span them, and section 5 the portable profile: the formats,
copies, conversions and raster conventions every device shares.
[`testing.md`](./testing.md) names each oracle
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
mode, but for those RHG1 has every build refuse, and its effect is undefined.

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
   value, a null handle, an empty aggregate or `false`. Device loss is one
   such value,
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
          │ uses                         │ uses, for a window
          │                              ▼
          │                   sparkles:rhi-present (presenter)
          │                     │ uses         │ uses
          ▼                     ▼              ▼
     sparkles:rhi ◄─────────────┘   sparkles:vulkan-wsi ──► sparkles:wsi
          │ uses                    (swapchain, surfaces)   (windows)
          ▼
     sparkles:range-alloc (heap space, texture placement, descriptor slots)
```

Arrows point from a package to the package it depends on. The range
allocators depend on Phobos alone and know nothing of the RHI; the RHI
supplies the few adapters that turn an extent into a texture or a slot
([range allocators](./range-alloc.md)). The allocators form a package of
their own, `sparkles:range-alloc`
([RHI-D8](./decisions.md#rhi-d8-the-range-allocators-are-the-package-sparkles-range-alloc)).

The presenter is part of this library but depends on the window system, so it
is a package of its own, `sparkles:rhi-present`, for every backend. The core,
`sparkles:rhi`, does not depend on it, so a headless program links no window
code
([RHI-D286](./decisions.md#rhi-d286-the-presenter-is-a-package-of-its-own)).

Painters own their records, their batching, their glyph atlases and their
image caches. `sparkles:image` is a co-designed consumer: its GPU path needs
chaining on the GPU without host waits, a [join](../../glossary.md#join) on
cancellation that never forgets a submission, device loss as a value, and
memory imported without a copy. The first three are requirements here
([submission](./submission.md)); the last is
[open question Q6](./decisions.md#q6-importing-caller-memory).

## 4. Requirements that span the topics

**RHG1: Errors are values.** Every operation that can fail **must** report
the failure as a `GpuError` value, a null handle, an empty aggregate or, from
a Boolean operation, `false`, and
**must not** throw or abort. Recording and submission **must** be
`nothrow @nogc`. Detail beyond the value **may** go to the diagnostic
callback. Where a call returns a handle and these pages name a value for its
failure, the handle is null and the callback's message **must** name the
value. A creation on a live device that has several faults **may** give the
value these pages name for any one of them, `unsupported` or `invalidArgument`
alike; an attempt of a presenter (RHW1) keeps the order its own requirements
state
([RHI-D241](./decisions.md#rhi-d241-a-creation-with-several-faults-may-name-any)).

Every build **must** refuse two kinds of programmer error. One is a wrong
argument of a submission: a queue the device has not, a null handle, a
completion point or a wait RHQ3 does not allow or on another device's
timeline, or a command buffer of another device or queue, not ended, named
twice or accepted already, which is `invalidArgument`, rejected. The other is
a command
buffer used out of its state, on a live device: a command recorded after its
`end` is dropped and reported to the callback, unless one of its leases has
ended ([RHW2](./presentation.md#requirements)), a second `end` returns
`invalidArgument`, a poisoned buffer's too, and an `end` with a render pass
open poisons ([RHC10](./commands.md#_1-recording)). An overflow buffer
([RHC11](./commands.md#_1-recording)) has no such state: it **may** be ended,
recorded into and named again at any time, and only its device and queue are
checked. The requirements name a few more where they stand. A handle of a
destroyed object is never among them.

What no other requirement settles of a call and its arguments, here and in the
presenter's calls, follows these rules
([RHI-D257](./decisions.md#rhi-d257-what-every-argument-may-be)):

- _Preconditions._ What a call is made on, a device, a pool, a command buffer
  or a presenter, **must not** be null. A handle **must** name an object that
  still exists, a command buffer one begun since its pool's last reset, but for
  a lease's, which [RHW2](./presentation.md#requirements) settles. Every object
  a call names **must** be of the call's device: the one passed, or that of the
  object the call is made on. A value **must** be one its type names. Nothing is
  promised of a call that breaks one of these, or any other rule whose breach no
  requirement gives a result: a build **may** run it, or refuse it with
  `invalidArgument`, a command's recording then poisoned. The debug mode
  **must** report one error for a call that names objects of another device,
  however many, beside the call's other errors
  ([RHI-D256](./decisions.md#rhi-d256-every-object-is-of-the-call-s-device)).
  It need not notice the handle of a destroyed object, whose address a newer one
  may have.
- _Null._ A null handle, or an empty heap, is what a failed creation gives.
  Destroying one does nothing. A command that names one is a programmer error
  and **must** poison its command buffer with `invalidArgument`, but for a
  setter outside a render pass, which has no effect at all, and for a pass's
  depth-stencil view, which a null one leaves out
  ([RHC3](./commands.md#_1-recording)). Any other call that names one **must**
  do
  nothing and fail, with `invalidArgument`, null or `false`.
- _Zero._ To ask for nothing is no error: a copy of no slots, a reservation of
  nothing, or an _empty command_. A command is empty when a count that the
  call itself gives is zero: the vertices, indices or instances of a direct
  draw, a dimension of a direct dispatch or of a `drawMesh`, the records of an
  indirect draw, or the bytes of both ranges of a memory copy. An indirect
  command with a record is not empty, whatever the record holds: the GPU reads
  it. An empty command **must** first get every check that another command
  gets as it is recorded, with the same result: its place, its PSO, the
  device's support, its handles, its root and its other arguments, the
  alignment of its ranges among them, but that a range of no bytes **may** lie
  in no heap and a count of zero needs no index and no record
  ([RHC6](./commands.md#_1-recording)).
  It **must** then record nothing: it takes no space of the pool, so a full
  one does not refuse it, makes no native call, uses nothing it names (RHG7),
  makes no access and contributes no coverage
  ([RHV2](./debug.md#_1-the-tracker)), and leaves the recording as it was
  ([RHI-D259](./decisions.md#rhi-d259-an-empty-command-records-nothing)). A
  heap, a descriptor heap, a texture's extent, levels and slices, and a
  texture region **must not** be empty. Zero general queues are one.
- _Past an end or a limit._ A call outside a recording **must** fail with
  `invalidArgument` for what the API or the objects it names rule out, an index
  or a range past its end among it, with `unsupported` for what only this device
  lacks, and with `outOfMemory` for a size or a count it has no room for,
  however large. Where it returns a handle, its message **may** name either of
  the first two. Such a failure, which a zero size from `getTextureSizeAlign`
  is not ([RHM7](./memory.md#_2-texture-heaps-and-placement)), is told to the
  diagnostic callback and, but for a
  `submit`'s, is no error of
  [RHV4](./debug.md#_2-what-the-debug-mode-checks). A command's argument
  past an end or a limit is a programmer error, which the debug mode
  **must** report where the call gives it, and not where the GPU reads it
  ([RHC6](./commands.md#_1-recording)). No check **may** let a sum or a
  product wrap.
- _Not finite._ A floating-point value that is not finite gives an unspecified
  result where no requirement says more.

Creating an object, a device included, whose native call fails for neither
memory nor a device loss **must** fail with `driverError`, or with null where
it returns a handle, and a report to the diagnostic callback, and **must**
leave the loss mark as it was. A presenter's creation follows
[RHW1](./presentation.md#requirements) instead, and a descriptor's write
[RHD3](./descriptors.md#requirements)
([RHI-D189](./decisions.md#rhi-d189-what-the-vulkan-backend-s-code-asked-to-have-said)).

**RHG2: Diagnostics.** The diagnostic callback **must** be called
synchronously on the thread whose call failed, with a message valid only for
the duration of the callback, and the callback **must not** call back into
the library. It is never called from the presenter's acquisition thread on
Metal ([RHW2](./presentation.md#requirements)), whose failures the next
acquire reports. It runs inside the failing call, possibly while one of the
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
Creating and destroying distinct objects, queries, timeline waits and
`quarantineDevice` **may** run concurrently on one device; a query or wait may
mark the
device lost, and raises the maximum of the timeline's attempted observations
([RHQ14](./submission.md#_1-queues-and-submissions)), which are also safe
concurrently. Waiting for the device to idle,
releasing parked presenter state
([RHW7](./presentation.md#requirements)) and destroying the device **must**
have exclusive access: they are quiesced operations, and the program
stops its other threads' use of the device first, so that no other call on
the device, a recording call included, is in progress; a command buffer left
open between recording calls is no such call. A presenter's calls are calls on
its device, and a reattachment is one on the old device and on the new. The
library **must not** take a lock on the recording path, but for the debug
mode's below.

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
containment, as a native queue handle, the retire queue or RHB9's view tables
may. A backend **may** hold one more lock, over the device's own lists, to
which every rule here applies. That lock gives no call a result of its own: a
call that cannot get it at once goes on without it, or waits for it as far as
these rules let it and then goes on, and it **must not** be held across a
native call that can wait
([RHI-D230](./decisions.md#rhi-d230-the-lists-lock-decides-nothing)). A device
with the debug mode selected ([RHV1](./debug.md#_1-the-tracker)) **may** have
one lock more, over what that mode tracks, and a recording call **may** take
it. It **must** be the last one taken: a call that holds any other may take
it, and none **may** take another, make a native call or run program code
while holding it. So it is never held for long, a wait for it needs no
deadline whatever the rules below ask of the others, and it gives no call a
result. An acquire that may not wait ([RHW2](./presentation.md#requirements))
**must not** wait for it either: the tracker's record of a lease is reserved
before, and filled without the lock. A call **must** pin its caller for it
from before it takes it until it has released it, and one that no other rule
pins **must not** be pinned for it while it runs program code, the diagnostic
callback included: the debug mode forbids a callback nothing that the same
call allows without it (RHG2). What else this requirement asks of a lock
applies to it
([RHI-D273](./decisions.md#rhi-d273-the-debug-mode-s-lock-is-the-last),
[RHI-D281](./decisions.md#rhi-d281-the-debug-mode-s-lock-pins-only-while-held)).
A wait
for one of these locks that counts against a timeout
([RHW2](./presentation.md#requirements)) **must** use its deadline form
(SYM3), except when the time the timeout leaves exceeds the room left on the
clock (`MonoTime`), its range less its reading, which the check compares in
ticks before adding the two, so that no sum wraps. That range ends at the last
deadline the lock treats as one, tick `long.max - 1`, since `MonoTime.max`
itself means no deadline to `sparkles.base.sync`
([RHI-D168](./decisions.md#rhi-d168-the-clock-ends-at-the-last-finite-deadline)).
That wait **must**
use the form without a deadline, so the longest timeout (`Duration.max`)
waits and never returns `timeout` at once, and it counts as requesting
what the timeout leaves, and leaves what remains of the timeout when it
returns (RHI-D93, RHI-D99). A timeout of zero tries the lock without waiting,
whatever the clock reads, and is never compared. That exception for a wait
without a deadline is not for the locks a Vulkan
presenter's call waits for, with a timeout or without one: each such wait
**must** have a deadline, so that it ends for a loss. It is the slice
([RHW2](./presentation.md#requirements)), not the timeout, that is compared
with the room, before the two are added, and shortened to fit it; where the
reading is at the end of the range or past it, the call tries the lock without
blocking and then reads the loss mark and the timeout again, as after any
slice
([RHI-D164](./decisions.md#rhi-d164-a-presenter-s-lock-always-has-a-deadline)).
Every call that may take one of these locks, the debug mode's apart, **must**
pin its caller
([SYK9](../base/sync/SPEC.md#_4-parkers)) for the whole call, so that a
wait for a lock blocks the thread as a native wait does and no other fiber
of that thread runs meanwhile; so **must** every call that runs the
program's completions and abandonments, a collection, a join and
`releaseAfterDrain`
([RHQ10–RHQ12](./submission.md#_3-retiring-and-joining), RHI-D97). One
thread at a time is then also one call at a time, and a call in progress,
the program code it runs included, is never a suspended fiber, so the
quiesced operations above need no rule for fibers (RHI-D90, RHI-D97).
The library waits through `sparkles.base.sync` only for these locks and, on
Metal, for its acquisition thread: an acquire, a reattachment or a destruction
waits there for an answer ([RHW2](./presentation.md#requirements)), by the
deadline form and its exception above where a timeout counts, and the thread
that marks the device lost wakes an acquire so waiting. A call that
waits through any other of its primitives than a lock **must** pin its caller
in the same way, and no pinned call waits on a `Condition`, which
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

The acquisition thread is the only thread the library starts. It **must**
start when the presenter is created and end in the presenter's destruction,
which joins it; it **must** call `nextDrawable` alone, once for each request
its presenter makes and never of itself again, run no program code, a
completion, an abandonment and the diagnostic callback included, and take none
of the locks above. Only the presenter it belongs to speaks to it, so it is no
use of the presenter or the device by a second thread.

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
release it at once. Destroying an object while a pending submission, a
`submit` in progress or a recorded command buffer not yet discarded still uses
it (RHG7), or before the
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
([RHQ4](./submission.md#_1-queues-and-submissions)); a lost one only after its
drain is established, or under quarantine. Where the wait of a live device's
destruction finds a loss, RHQ6 says whether the drain is established, and
where it fails in any other way it is not: the device is then lost, and
quarantined as RHQ8 says. A presenter whose cleanup cannot be
discharged marks its device lost and quarantined
([RHQ15](./submission.md#_2-device-loss)).

**RHG7: Last use.** An object, a range of a heap or a descriptor slot is in
use by every command buffer that names it in a recorded command, which a
dropped one ([RHC11](./commands.md#_1-recording),
[RHW2](./presentation.md#requirements)) and an empty one (RHG1) are not, from
recording until the
command buffer is discarded
([RHC1](./commands.md#_1-recording)) or its accepted submission is observed
complete; the handles of a lease are the exception, in use by a recording not
yet accepted only until the lease ends
([RHW2](./presentation.md#requirements)); what a command reaches only through
root data or a descriptor slot is in use from the acceptance of the submission
that reaches it until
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
creation or by explicit reservation; a request past the reservation **must**
fail with `outOfMemory` before it commits anything
([RHC11](./commands.md#_1-recording),
[RHQ14](./submission.md#_1-queues-and-submissions)). Object creation,
presenter rebuilds and an acquire that lacks a set of semaphores and fence
([RHW2](./presentation.md#requirements)) **may** allocate; the acquisition
thread, with everything
it hands over, is allocated at the presenter's creation, which fails with
`outOfMemory` if it cannot start. The debug mode and the native
drivers' own allocations are outside this promise.

_Rationale:_ The D attributes forbid the garbage collector and exceptions,
not `malloc` or a driver's pools. The promise is what the prototypes can
meet now; a bound on every allocation is measured before it is promised.

**RHG5: Capabilities are queried, not assumed.** A device **must** report
its path, its queues, its texture-heap alignment, its copy granularity and
timestamp valid bits for each queue, its timestamp precision, its root
alignment, its largest timeline step, its largest two-dimensional texture and
index value, the uses of every format (RHG9), whether readback memory is
cached, its optional features
(mesh shading, 32-bit atomics and `largeIndices` among them) and its limits in one
capability record, and after a loss whether the drain is established. A
capability that a backend cannot measure **must** be reported as absent
rather than with a placeholder value. A program **must
not** size root data by any capability: the root is always one pointer.

_Rationale:_ A push-data size of 256 bytes means nothing on Metal, which has
no push data, and Metal makes as many command queues as it is asked for, which
says nothing of how safely they wait for each other
([RHB20](./backends.md#_3-metal-4)). A placeholder that
looks like a measurement is worse than none.

**RHG6: Device selection fails with a reason.** Device creation **must**
fail with `unsupported` when no physical device meets the selected backend's
requirements ([backends](./backends.md)), and **must** name each missing
extension or feature of the best candidate to the diagnostic callback.

## 5. The portable profile

The profile is what a program may rely on without a query, and what a test
may expect without running another backend first. Each rule is the smaller of
what Vulkan 1.4 requires of every device and what Metal 4 documents for
Apple7, its oldest GPU family; the sources stand under each rule, and
[RHI-D105](./decisions.md#rhi-d105-the-portable-profile) says what was chosen
between them.

**RHG9: Required formats.** Every device **must** support the uses marked
here, for two-dimensional textures of at least 8,192 texels a side, their mip
levels and their array slices:

| Format                                            | Sampled | Filtered | Colour target | Blended | Storage | Depth target | Stencil target | Copied | Blitted |
| ------------------------------------------------- | ------- | -------- | ------------- | ------- | ------- | ------------ | -------------- | ------ | ------- |
| `r8Unorm`, `rgba8Srgb`, `bgra8Unorm`, `bgra8Srgb` | yes     | yes      | yes           | yes     | query   | —            | —              | yes    | yes     |
| `rgba8Unorm`, `rgba16Float`                       | yes     | yes      | yes           | yes     | yes     | —            | —              | yes    | yes     |
| `rgba32Float`                                     | yes     | query    | yes           | query   | yes     | —            | —              | yes    | yes     |
| `r32Uint`                                         | yes     | —        | yes           | —       | yes     | —            | —              | yes    | yes     |
| `d16Unorm`                                        | yes     | query    | —             | —       | —       | yes          | —              | yes    | —       |
| one of `d24UnormS8Uint` and `d32FloatS8Uint`      | query   | query    | —             | —       | —       | yes          | yes            | —      | —       |

The capability record **must** report every cell marked _query_, which of the
two depth-stencil formats the device has, and the same uses for every other
format and texture type of the API (RHG5). A dash is a use no device offers
through this API.
_Filtered_ is sampling with a linear minification, magnification or mip
filter. _Storage_ is reading, or writing, in a shader; doing both to one
texture in one command is a use of its own, always queried. A texture has one
sample: the contract has no multisampled textures. A Vulkan device whose
framebuffer width or height limit is below 8,192 **must not** be selected
([RHG6](#_4-requirements-that-span-the-topics)): that is this library's
condition, since Vulkan 1.4 promises 7,680. A texture or a PSO that
asks for a use its format lacks **must** be refused, the texture as
[RHM7](./memory.md#_2-texture-heaps-and-placement) refuses an unsupported
description and the PSO by a null result; sampling an unfiltered format with
a linear filter is a programmer error.

_Sources:_ Vulkan's [required format
support](https://docs.vulkan.org/spec/latest/chapters/formats.html#features-required-format-support)
and [required limits](https://docs.vulkan.org/spec/latest/chapters/limits.html#limits-minmax);
the Apple7 column of Apple's [Metal Feature Set
Tables](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf) of
23 October 2026.

**RHG10: Regions and copies.** A texture region is a mip level, a run of
slices, an offset and a non-zero extent, both in texels and in three
dimensions. Its slices are array layers, a cube's face being one: a 3D texture
has the one slice 0, and its depth planes are chosen by the offset and the
extent in z, which for every other texture are 0 and 1. A render view's slice
of a 3D texture, which is a depth plane ([RHC3](./commands.md#_1-recording)),
is no region's. In each dimension
the offset and the extent **must** be multiples of the _granule_: the format's
block size times the copy granularity of the command buffer's queue, which
the capability record gives in blocks. The extent alone **may** fall short of
a multiple, and only where the region ends exactly at the mip level's edge;
an offset never may. A general and a compute-only queue **must** report a
granularity of one block. A granularity of zero means that the queue copies
only whole mip levels: the offset **must** be zero and the extent the
level's. A region **must** lie within its mip level, and its slices within the
texture's.

The two textures of a copy or of a blit **must** both be 3D or neither. Vulkan
copies depth planes into array layers and back, blits them so only with an
extension no backend requires, and Metal's copy has no such pairing, so a
program goes through memory, or draws
([RHI-D262](./decisions.md#rhi-d262-slices-are-layers-and-planes-are-depth)).

A copy between textures **must** have the same format and the same number of
slices on both sides, in a format RHG9 or the capability record marks as
copied; it **must** preserve every bit. Its two regions **must** have the same
extent in texels, which satisfies the granule rule at both mip levels. Those
levels **may** differ in size, and the two regions **may** lie in one texture,
where no texel **may** lie in both: in each subresource that both name,
whatever its place in each run, their boxes of texels are disjoint. A copy to
or from memory lays the region out as rows of blocks, the first row the
region's top row, and a slice pitch apart its slices or, for a 3D texture, its
depth planes, the lowest first, its pitches as
[RHC7](./commands.md#_1-recording) says.

_Sources:_ Vulkan's
[`VkQueueFamilyProperties`](https://docs.vulkan.org/refpages/latest/refpages/source/VkQueueFamilyProperties.html)
and [`VkImageCopy2`](https://docs.vulkan.org/refpages/latest/refpages/source/VkImageCopy2.html);
Metal's [texture copy](<https://developer.apple.com/documentation/metal/mtl4computecommandencoder/copy(sourcetexture:sourceslice:sourcelevel:sourceorigin:sourcesize:destinationtexture:destinationslice:destinationlevel:destinationorigin:)>),
which needs one format and one sample count.

**RHG11: Blits.** A blit scales one region into another with as many slices,
each within its mip level and neither mirrored. The source **must** be marked
as blitted, the
destination too, and both **must** be of one class:

| Class                             | Filters                                             |
| --------------------------------- | --------------------------------------------------- |
| normalized, sRGB and float colour | nearest; linear where the source format is filtered |
| unsigned integer colour           | nearest                                             |
| signed integer colour             | nearest                                             |

No depth or stencil format is blitted. The source and the destination **must**
have no [subresource](./commands.md#_2-synchronization) in common, so a slice
of one **must not** be any slice of the other, nor one depth plane of a mip
level the source of another: a program that scales part of a target into
itself copies it out first. Each slice takes its texels from the slice at the
same place of the source's run. The texel at `i` of a destination region `d`
texels wide takes the source at `(i + 0.5) × s / d` texels from the left edge
of a source region `s` wide, and likewise down and, in a 3D texture, in depth.
Nearest takes the texel that holds that position; on a boundary between two it
**may** take either. Linear weighs the nearest texels about it, those of two
depth planes in a 3D texture among them, and where a neighbour lies outside
the source region **may** read it or the region's edge texel, but never past
the mip level's edge. The result is converted to the destination's format
(RHG12).

A copy or a blit whose formats RHG10 or RHG11 do not pair, or whose filter
its class lacks, is a programmer error that every build **must** catch: the
command records nothing and poisons its command buffer with
`invalidArgument` ([RHC11](./commands.md#_1-recording)). A region, a pair of
regions or a pair of texture types that these rules do not allow is a
programmer error the debug mode reports, one for the command beside any other
([RHV4](./debug.md#_2-what-the-debug-mode-checks)).

_Sources:_ Vulkan's
[`vkCmdBlitImage2`](https://docs.vulkan.org/refpages/latest/refpages/source/vkCmdBlitImage2.html)
and [`VkBlitImageInfo2`](https://docs.vulkan.org/refpages/latest/refpages/source/VkBlitImageInfo2.html);
Metal 4's [compute
encoder](https://developer.apple.com/documentation/metal/mtl4computecommandencoder)
has no scaled blit, so the backend draws one
([RHB19](./backends.md#_3-metal-4)).

**RHG12: Conversion and rounding.** A shader output, a blended result, a
clear value and a blit **must** be converted to the format they are written
in so:

| Destination | Conversion                                                                        | A test allows                                   |
| ----------- | --------------------------------------------------------------------------------- | ----------------------------------------------- |
| normalized  | clamped to 0–1, then one of the two nearest values of the format; 0 and 1 exactly | one value apart; none for 0 and 1               |
| sRGB        | clamped, colour encoded, alpha as normalized                                      | one value apart; none for 0 and 1               |
| float       | one of the two nearest values; NaN and values past the largest are unspecified    | the two nearest; none for a representable input |
| integer     | exact; a blit clamps to the destination's range                                   | none                                            |

Sampling an sRGB texture **must** decode colour to linear before filtering, a
blit **must** read its source as sampling does, and blending on an sRGB target
**must** happen in linear values. A linearly filtered result **may** be one
value further apart, for the arithmetic before the conversion; a test of a
linear filter uses positions whose weights are multiples of 1/16, the coarsest
step Vulkan allows, and a test of a nearest blit that expects one particular
texel positions at least 1/8 of a texel from a boundary. At a position exactly
on one a test takes either neighbour. Copies convert nothing.

A clear value for an integer format **must** be saturated by the library to
the range of the format's components, before the driver sees it, after its
fraction is dropped; a NaN gives 0. It is given as a float, so a whole number
is exact up to 2^24. A depth clear that a pass makes **must** be saturated by
the library to 0–1 without dropping its fraction, a NaN giving 0, on every
depth format. A
stencil clear value has 8 bits, as every stencil has. In any other conversion,
a blend's apart, a NaN gives an unspecified value, and so does an infinity as
a colour's clear value
([RHI-D250](./decisions.md#rhi-d250-what-a-pass-does-to-its-attachments)).

A blend has an interval of its own in place of the table's last column, since
an implementation **may** compute it one step at a time, each at the
destination's precision and rounded to either neighbour. The stored component
**must** lie in the interval that these steps give, in linear values. Each
step computes the lowest and the highest result its inputs' intervals allow,
then rounds the lowest down and the highest up, each to a value of the
destination's format, and leaves one that is such a value as it is:

1. The source components and the blend constants, clamped to 0–1 first unless
   the format is float. The destination's components are exact, as stored,
   decoded on an sRGB target.
2. One minus a factor's input, where the factor is that. The saturated source
   alpha of a colour is the smaller of the source alpha and one minus the
   destination alpha, that of an alpha is one.
3. The source times its factor, and the destination times its own.
4. Their sum or difference, clamped to 0–1 unless the format is float. This
   step's interval is the result's, the conversion included.

The minimum and the maximum take no factor: the smaller, or the larger, of the
source's interval after step 1 and the destination. The values rounded to are
those of the component being written. On an sRGB target a colour's are the
decoded ones, and an alpha or an alpha constant, and one minus it, are rounded
to the 256 values of a linear 8-bit alpha, also where the format stores none. In a float format without a sign they are the component's finite
values, in its own range and precision, and their negatives; there the result
alone, that of the minimum and the maximum included, is raised to zero where
it is below. A float blend is unspecified where an end of one of these
intervals, before it is rounded, lies past the component's largest value, of
either sign.

A blend of the component _uses_ the source's and the destination's component,
whatever the factors, zero included, and each further colour, alpha or constant
that a factor names, the saturated source alpha naming both alphas, where the operation takes factors. An input it uses that is
not finite makes the component unspecified, on every target, and one it does not
use is ignored. A destination alpha that the format lacks is one. An integer
format is never blended, and RHG9 refuses a PSO that asks for it.

With `step(x)` the distance between the values about `x`, blending by the source
alpha `a` and one minus it is off by at most about `(S + D) * step(a) + a *
step(S)` for the operands, and by one step for each of the complement, times
`D`, the two products and the sum.

_Sources:_ Vulkan's [floating-point to normalized
conversion](https://docs.vulkan.org/spec/latest/chapters/fundamentals.html#fundamentals-fpfixedconv),
[floating-point format
conversion](https://docs.vulkan.org/spec/latest/chapters/fundamentals.html#fundamentals-fp-conversion)
and
[blending](https://docs.vulkan.org/spec/latest/chapters/framebuffer.html#framebuffer-blending).
Vulkan computes a blend at no less than the destination's precision and bounds
neither its error nor a filter's as a test needs, and Apple publishes no bound
for either, so both are chosen here
([RHI-D239](./decisions.md#rhi-d239-a-blend-lies-in-the-interval-of-its-steps)).
Vulkan
[casts](https://docs.vulkan.org/refpages/latest/refpages/source/VkClearColorValue.html)
an integer clear value to fewer bits and saturates none.

**RHG13: Raster conventions.** On every path:

- The image's origin is its top-left corner, x to the right and y down, in
  viewports, scissors, regions and texture coordinates alike. Row 0 of a
  copied region is its top row, and texture coordinate (0, 0) is the corner
  of texel (0, 0).
- Clip space has x = −w at the viewport's left edge and y = −w at its top.
  Depth runs from z = 0, which maps to the viewport's minimum depth, to
  z = w, its maximum; primitives are clipped to that range.
- A viewport lies within the render area, edges included, its offset, width
  and height finite and the last two positive, and has depths with 0 ≤ minimum
  ≤ maximum ≤ 1. A scissor lies within the render area and **may**
  be empty, with a width or a height of zero: a draw under an empty one covers
  no pixel, and whether its vertex, task or mesh shaders run is unspecified.
  Any other viewport or scissor is a programmer error.
- The front of a triangle is the side whose vertices run counter-clockwise
  in the image as displayed. `CullMode` names the winding it removes, and
  culling **must not** change which side is the front: the front and back
  stencil states and a shader's front-facing input follow the winding alone.
- A pixel is covered when its centre is inside the triangle. A centre on an
  edge that two triangles share is covered by exactly one of them, which one
  being unspecified.
- Indices are 16 or 32 bits wide. A 32-bit index **must not** exceed the
  reported largest index value, at least 2^24 − 1. The all-ones index of
  either width **must not** be used: Metal always starts a new primitive at
  it, and the contract has no primitive restart.
- Flat shader inputs **must** be equal at the vertices of a primitive, since
  which vertex provides one is unspecified.

_Sources:_ Vulkan's [polygon
rasterization](https://docs.vulkan.org/spec/latest/chapters/primsrast.html#primsrast-polygons-basic),
[viewport](https://docs.vulkan.org/refpages/latest/refpages/source/VkViewport.html)
and [limits](https://docs.vulkan.org/spec/latest/chapters/limits.html#limits-maxDrawIndexedIndexValue);
Metal's
[viewport](<https://developer.apple.com/documentation/metal/mtlrendercommandencoder/setviewport(_:)>),
[scissor](<https://developer.apple.com/documentation/metal/mtl4rendercommandencoder/setscissorrect(_:)>),
[winding](<https://developer.apple.com/documentation/metal/mtlrendercommandencoder/setfrontfacing(_:)>),
whose own default is clockwise, and [indexed
draws](<https://developer.apple.com/documentation/metal/mtlrendercommandencoder/drawindexedprimitives(type:indexcount:indextype:indexbuffer:indexbufferoffset:)>).

**RHG14: State at the start of a pass.** `beginRenderPass` **must** set, in
every segment of a suspended pass too, whatever the command buffer set
before:

| State                   | Value                                          |
| ----------------------- | ---------------------------------------------- |
| viewport                | the whole render area, depth 0 to 1            |
| scissor                 | the whole render area                          |
| depth and stencil state | no depth test, no depth write, no stencil test |
| blend constants         | 0, 0, 0, 0                                     |

A raster PSO description that leaves a field out means: cull nothing, no
depth bias, no blending, every component written.

_Sources:_ Metal starts an encoder with [blend constants of
zero](<https://developer.apple.com/documentation/metal/mtlrendercommandencoder/setblendcolor(red:green:blue:alpha:)>);
Vulkan's [dynamic blend
constants](https://docs.vulkan.org/refpages/latest/refpages/source/vkCmdSetBlendConstants.html)
have no value until set and otherwise outlive a pass, so that backend sets
them.
