---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Decisions and open questions

## Introduction

[The specification](./SPEC.md) is authoritative for requirements; this page
records why its central choices were made and what is still undecided. A
decision is `accepted` when the owner made it, or when the author made it
under a delegation of the owner's that its State names, and `proposed` when it
is the authors' recommendation awaiting the owner. An open question names the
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

**State:** proposed; its account of the original corrected by RHI-D102
(owner, 2027-01-02) · **Revisit when** a platform's presentation cannot
be joined to a timeline-signalled submission.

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

### RHI-D9: One producer queue per timeline

**State:** accepted (owner, 2026-12-19) · **Revisit when** a workload needs
one counter advanced by several queues and a join submission costs too
much.

An independent architecture review of the draft found that with several
queues signalling one timeline, a reached value proved nothing about the
lower ones, so a program could free memory a slower queue still read. The
owner chose the simplest proof: a timeline belongs to one queue, whose
signals complete in submission order, and work from several queues meets at
an empty join submission (RHQ2, RHQ3). The alternative, a library that holds
back each value until all lower ones complete, needs bookkeeping per value
and can stall unrelated work.

### RHI-D10: Only timeline waits order work across submissions

**State:** accepted (owner, 2026-12-19); superseded in part (owner,
2026-12-22): on one queue by RHI-D68, a barrier there ordering against
earlier submissions, and its last clause, that an observation orders later
submissions, by RHI-D58 · **Revisit:** with RHI-D68.

Every conflicting pair of accesses in two submissions — not only a write
then a read — needs a chain of timeline waits, on one queue as on two
(RHS5); barriers act only within a submission (RHS1). A barrier carried
across a submission boundary would let one queue overlap more work, but
would force the debug mode to carry every queue's history across submits.
A host observation by wait or by query (RHQ4) permits reuse and readback,
the latter after a barrier to the host (RHS3), and orders after the observed
work every submission whose `submit` call begins after it (RHI-D18).

### RHI-D11: Slots and root data freeze from submission to completion

**State:** accepted (owner, 2026-12-19) · **Revisit when** a program needs
recordings that replay with the slot contents of their recording time.

The GPU reads root data and descriptor slots when a command runs, so the
CPU may change them until the first submission that reads them is
accepted, and not again until it is observed complete (RHC2, RHD4).
Capturing slots at recording time would make a recording reproducible but
forbid streaming into a recorded, unsubmitted frame. What a shader writes
through its root follows the ordinary dependency rules.

### RHI-D12: The debug mode is exact over the events it is given

**State:** accepted (owner, 2026-12-19) · **Revisit:** Q4, or when shader
instrumentation is funded.

The debug mode cannot see a pointer a shader picks from GPU data, nor a CPU
store no call announced. Its promise is exact over recorded commands,
declared pipeline accesses and announced host accesses, and it reports
hazards, possible hazards from conservative declarations, and incomplete
coverage apart (RHV2, RHV8, RHV9). Shader instrumentation stays out of R3.

### RHI-D13: One wire schema on every path

**State:** accepted (owner, 2026-12-19) · **Revisit when** a native layout
measurably beats the schema on a hot path.

Root data and every struct a shader reads through a pointer have the D
struct's layout on every path: little-endian, scalar, no 3-component
vectors, 64-bit pointers, unsigned 32-bit indices, roots at the device's
root alignment, null roots only where declared, and only 32-bit relaxed
atomics where offered (RHP3, RHP11, RHP12). Packing per path would allow
each native layout, but records the GPU writes on one path could then not
be read by a shader built for another, and every host packer would need a
variant per path.

### RHI-D14: Recording and submission allocate only what was reserved

**State:** accepted (owner, 2026-12-19) · **Revisit when** R8 has measured
the painters' allocation profiles.

The promise is the D attributes `nothrow @nogc`, plus no allocation past
what pools and queues reserved, with failure before commit (RHG8, RHC11,
RHQ14). Depth-stencil states are objects made before recording (RHP7). The
debug mode and the drivers' own allocations are outside it, and a strict
zero-allocation budget is measured before it is promised.

### RHI-D15: No reclamation without a proven drain

**State:** accepted (owner, 2026-12-19) · **Revisit:** Q6.

Only a `waitIdle` that returns `deviceLost` after the driver reports the
device idle establishes the drain (RHQ6), as each backend defines it
(RHB17). A drain that cannot be
established quarantines the device's memory for the rest of the process
(RHQ15); no timeout authorizes reuse. Restarting the process is the
program's alternative when it cannot afford the retained memory.

### RHI-D16: A presenter survives loss, and an acquired image is a lease

**State:** accepted (owner, 2026-12-19); what a lease allows once its
generation has retired settled by RHI-D114 · **Revisit:** Q8, resolved by RHI-D119.

The presenter object and its window survive a device loss, and only the
native surface and swapchain state is rebuilt when it is reattached (RHI-D53), which waits for
the lost device's drain, since the window's surface stays with that device
until then (RHQ8, RHW7). An
acquired image is a lease for one acquisition serial within one generation,
and presenting returns the submission's outcome apart from the
presentation's (RHW2, RHW9). A Metal presenter shares the lease and the two
outcomes (RHI-D119).

### RHI-D17: Tagless allocators need disjoint spaces

**State:** accepted (owner, 2026-12-19) · **Revisit when** a consumer must
compose allocators over shared coordinates.

Without a tag, an extent's owner is computable only from its coordinates,
so combinators that route frees require their parents' spaces to be
disjoint and refuse to be built otherwise. A double free is detected while
the extent's units stay free; a stale copy freed after its units were
reused is the caller's error. A retiring allocator only accepts parents that
free in any order (RAL10, RAL17). Debug generations, which would catch a
stale copy, are not part of R1.

### RHI-D18: An observation starts a new lifetime

**State:** superseded by RHI-D58 (owner, 2026-12-22); first accepted
(owner, 2026-12-19).

An observation that certifies every use of some bytes ends their conflict
history: every submission whose `submit` call begins after it on the host
is ordered after the certified work, on any
queue, and the bytes may be reused after the timeline that ordered them is
gone (RHQ4, RHS5, RHG7). The backend realizes the ordering with waits on
its own per-queue timelines (RHI-D33). The alternative, carrying wait edges
through every reuse, keeps timelines alive for as long as an arena recycles
memory.

### RHI-D19: Recorded handles are pinned at recording, reached targets at submission

**State:** accepted (owner, 2026-12-19) · **Revisit when** a streaming
consumer needs a slot's target captured before submission.

Objects a command names are in use from recording; objects reached through
a descriptor slot or root data are in use from the acceptance of the
submission that reaches them, as the slots stand at the `submit` call
(RHC2, RHD4, RHG7). A slot rewritten before submission frees its old view.

### RHI-D20: Initialization is an ordinary write

**State:** accepted (owner, 2026-12-19) · **Revisit:** never without a
measured cost.

`initializeTexture` is a `transferWrite` of every subresource and needs the
same barriers and waits as any transfer write; it publishes nothing
implicitly (RHM8). After an alias handoff the old objects are dead and are
created again, never reactivated; a slot that named an old view may be
rewritten but not read until it is (RHM9).

### RHI-D21: Presentation reports every exit and owns its cleanup

**State:** accepted (owner, 2026-12-19); its exits completed by RHI-D110 for
a present fence that cannot be prepared · **Revisit:** Q8, resolved by RHI-D119.

The presentation outcome adds "not attempted" and "failed to enqueue", and
an accepted submission's point is always returned. The presenter owns each
acquisition's signal cycle through every exit, as RHW9's table says, and
marks the device lost and quarantined when a cycle cannot be discharged
(RHI-D26, RHI-D31).

### RHI-D22: Portable indices stay below 2^31

**State:** accepted (owner, 2026-12-19) · **Revisit when** the D shader
compiler lowers unsigned 32-bit indexing without `Int64`.

A portable shader keeps an index that steps a pointer below 2^31 and the
addressed range within its heap; the full unsigned range sits behind the
`largeIndices` capability (RHP11). Verified unsigned lowering would mean
changing the shader compiler before R2, and widening every index would
need `Int64`, which a buffer-only heap-path module may not (RHP2).

### RHI-D23: Double-free detection is never switched off

**State:** accepted (owner, 2026-12-19) · **Revisit:** after R1 measures.

Exact detection of a double free before reuse (RAL17) stays on in every
build mode, benchmarks included. If it costs the margin RAL16 sets, R1
records the measured figures and the owner lowers RAL16's bounds to them;
the check is never disabled to meet a bound.

### RHI-D24: Allocator hooks do not reenter

**State:** accepted (owner, 2026-12-20) · **Revisit when** a workload needs
a space whose placement allocates from its own binding.

A hook may not change the allocator that called it, its parents, or anything
sharing a parent with it, even while a failure unwinds; every combinator is
marked busy through each of its public calls and halts on reentry, in every
build, a parent
shared by reference carries the detection itself, and a release hook cannot
throw (RAL18). Supporting reentry
would need mutation isolated from the snapshot rollback and reuse deferred
until a release completes.

### RHI-D25: A lost device keeps the order of destruction

**State:** accepted (owner, 2026-12-20) · **Revisit when** a program cannot
tear down a lost device's objects in dependency order.

A loss lifts the restrictions on GPU use only: children are still destroyed
before their parents and everything before the device (RHG4, RHQ8), as
Vulkan requires of `vkDestroyDevice` even after a loss. A program whose
drain keeps failing calls `quarantineDevice`, and the retire queue
then abandons its held releases, which free only host-side state (RHQ12,
RHQ15, RHI-D30). Arbitrary order
would need dependency records kept past the drain, or a specified cascade
that invalidates outstanding child handles.

### RHI-D26: Presentation cleanup is retried by the presenter's own calls

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q8, resolved by RHI-D119.

The present fence is prepared before acceptance, and a failure to prepare it
rejects the submission. A failed cleanup is retried one step at a time by
the presenter's next acquire that is not paused, on entry and before it
requests an image, or by its next present, discard or destruction;
destruction discharges every step. If one still fails on a live device, the
device is marked lost and quarantined (RHI-D31); on a lost device the
presenter is destroyed after the drain, which discharges the steps, or
under quarantine, which retains them (RHW2, RHW7, RHW9, RHQ15). An
explicit service call would add API surface for a case only failures
reach.

### RHI-D27: The entry of `submit` decides what an observation orders

**State:** accepted (owner, 2026-12-20); its first sentence superseded by
RHI-D58 (owner, 2026-12-22), since an observation orders no submission,
whenever it is made; the sentence on reservation failures stands ·
**Revisit:** with RHI-D32.

The observations that happen before a `submit` call begins are fixed at its
entry, and only they order the submission (RHQ4, RHV3); one made during the
call orders nothing for it. A failure while making the reservations stays a
rejection even when another thread observes a loss meanwhile, since no point
was consumed; a call past them takes the driver's outcome or is uncertain
(RHQ16, RHI-D32).

### RHI-D28: A descriptor slot is typed by its last write

**State:** accepted (owner, 2026-12-20) · **Revisit when** a workload must
sample and store through one slot.

A slot's kind, view type and format come from its last successful write,
and a shader uses it only as that kind (RHD8). Dual access would make every
backend keep a sampled and a storage view per slot.

### RHI-D29: A command does not overwrite its own fixed inputs

**State:** accepted (owner, 2026-12-20) · **Revisit when** every backend
can prove it snapshots index data and indirect arguments.

A shader write over the index data or indirect arguments of its own command
is a programmer error (commands section 2), so backends that fetch those
inputs while the command runs stay correct.

### RHI-D30: Quarantine abandons held releases

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q6.

`quarantineDevice` only marks the device. Each held release has a
completion and an abandonment, and exactly one runs: `releaseAfterDrain`
completes the held releases after the drain and abandons them under
quarantine (RHQ10, RHQ12, RHQ15). An abandonment may destroy host-side
state and never makes memory or a slot the GPU can reach reusable; the
library's texture and slot releases drop their deferred frees (RHM10).
Making every release abandonment-safe instead would put a hidden branch in
every caller, untestable from outside.

### RHI-D31: A presenter cleanup that cannot be discharged loses the device

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q8, resolved by RHI-D119.

When a presenter's destruction cannot discharge its cleanup on a live
device, the presenter marks the device lost and quarantined; admission
closes and the program recreates the device, as after any loss (RHW9,
RHQ15). There is no live quarantined device, so no private submission is
left without an observer. A presenter destroyed on a lost device whose
drain is not established parks
its native state until `releaseParkedPresenters` after the drain, or for
good under quarantine (RHI-D39); `waitIdle` and `destroyDevice` never touch
the window system (RHW6, RHW7). Keeping the
device open would preserve the other windows at the cost of a separate
retention rule for the private work.

### RHI-D32: A native rejection survives a concurrent loss

**State:** accepted (owner, 2026-12-20) · **Revisit when** a backend's
driver can report a memory failure after enqueuing work, or the RHI gains
a host-side signal or a timeline shared by queues, either of which could
reach a rejected submission's point during its call (RHI-D62).

A native memory failure stays a rejection even when another thread observes
the loss during the call, since the driver left everything it names
unaffected; any native result outside RHQ14's rejected list is uncertain
and marks the device lost (RHQ14, RHQ16). RHI-D62 comes first: a
submission whose point an observation already reported reached is
accepted, whatever the call's native result. Forcing uncertainty would retain
objects no submission uses.

### RHI-D33: Observations order later submissions through per-queue timelines

**State:** superseded by RHI-D58 (owner, 2026-12-22); first accepted
(owner, 2026-12-20).

Each queue has an internal timeline that every accepted submission
signals. An observation raises per-queue watermarks, and each `submit`
waits at the watermarks read at its entry; the waits are already
satisfied, so they order memory without stalling (RHQ4). A barrier orders
only its own queue, and a signal makes writes available only to a
submission that waits for it, so neither realizes RHI-D18 across queues.
Narrowing RHI-D18 to explicit waits would put the edges back into every
program.

### RHI-D34: A bump range frees only its last allocation

**State:** accepted (owner, 2026-12-20) · **Revisit when** a workload needs
stack-ordered frees from one arena.

A bump range frees the extent its last allocation handed out, once and
before any other allocation or free, or everything at once (RAL7). That is
enough to undo a failed placement and keeps double-free detection exact in
constant state, for live extents; freeing older extents would need a record of every live
extent to tell one from retained padding.

### RHI-D35: Declared accesses carry stages and kinds

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q4.

A declared access names the shader stages that make it and, for a slot,
whether it samples or uses storage (RHV2). A conflict, or any programmer error of RHV4
that only a conservative
declaration implies, is a possible hazard, never an API error (RHV4, RHV8).
Requiring exact declarations for these checks would exclude useful
conservative workloads.

### RHI-D36: Queue zero serializes its native calls when presenting

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q8, resolved by RHI-D119.

On a device with presentation enabled, several threads may use queue zero
at once: the library holds a lock from a call's reservations to its
publication, never while an acquire waits for an image (RHG3, RHW6). A
waiting acquire then never delays another thread's submission; presents
use a reserved queue where one exists (RHI-D43). Presenter calls
themselves run on the window connection's owner thread (RHI-D37), so the
lock serves the program's render threads, not several presenter threads.

### RHI-D37: Presenter calls run on the connection's owner thread

**State:** accepted (owner, 2026-12-20); the timeout bounds the wait an
acquire requests, not its duration (RHI-D109), and the program makes the
borrow ready, which the presenter only uses (RHI-D162) · **Revisit:** Q8,
resolved by RHI-D119, or a window
system whose connection is free-threaded on every platform.

The display borrow is the window system's: Wayland and AppKit confine it to
an owner thread and refuse a second borrow. A presenter is used on that
thread, holds the borrow only while it calls into the window system, and
an acquire's native wait is bounded by the timeout the program passes
(RHW6). The cost is that one connection's windows are paced one after
another on its owner thread, and a FIFO present, which takes no timeout,
can stall the others. Waiting without the borrow in short slices has no
clean Vulkan mechanism.

### RHI-D38: D33's waits are checked by an intercepting layer

**State:** superseded by RHI-D58 (owner, 2026-12-22); first accepted
(owner, 2026-12-20).

The validation layer forgets accesses at a host observation, and RADV and
lavapipe are coherent, so no native run on the project's hardware can show
a missing watermark wait. Slice R2 passes a test that records every
native submission's waits (RHI-D50) and checks the exact ones, and fails with them removed;
D33's native justification is Vulkan's text (RHQ4, oracle 23 L3). A run on
a non-coherent GPU gates production use. Narrowing RHI-D18 to explicit
program waits would need no hidden waits, at the cost RHI-D33 rejected.

### RHI-D39: A presenter destroyed on a lost device parks its native state

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q8, resolved by RHI-D119.

A presenter destroyed on a lost device whose drain is not established,
whether its destruction began before or after the loss was observed,
provided its native release had not begun, releases its host-side state and parks its native state with the device;
its window stays alive. `releaseParkedPresenters`, called with the borrow
on the connection's owner thread after the drain, releases it; under
quarantine it is retained for good (RHW7, RHV4, oracle 23 F1). No verdict
then depends on which side of the observation a destruction began; the
decision is made once, when native release begins (RHI-D47).

### RHI-D40: Presenter creation reserves its destruction's cleanup

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q8, resolved by RHI-D119.

Creation reserves the library's memory that destruction's consuming
submissions need, and a rebuild or reattachment that needs more reserves
it first; a driver's own memory failure, which no reservation prevents, is
retried up to a bound (four attempts in all, RHI-D48), and only past it reaches RHI-D31's loss of the
device (RHW9). Without the reservation, memory pressure would turn into a
lost device that retains its memory while the rebuild needs more.

### RHI-D41: The acquire's image bound follows the present mode

**State:** accepted (owner, 2026-12-20); the images it counts are the current
swapchain's (RHI-D114) · **Revisit:** Q8, resolved by RHI-D119.

The bound past which an acquire returns `timeout` uses the minimum image
count the surface reports for the swapchain's present mode, through
`VK_KHR_surface_maintenance1` (or its EXT predecessor, RHI-D45), which swapchain
maintenance already requires and RHW1 checks; the refusal is the library's rule, stricter than Vulkan's (RHW2).
The swapchain names only its present mode at creation, so Vulkan's own
bound is that same minimum, and the image count is read from the swapchain
after creation (RHI-D61).

### RHI-D42: A program's release may omit its abandonment

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q6.

A program supplies a completion and may supply an abandonment; without one,
abandonment drops the release and runs nothing (RHQ10). Requiring both
would burden every caller for a path only quarantine reaches.

### RHI-D43: Presents use a reserved queue where the device has one

**State:** accepted (owner, 2026-12-20) · **Revisit:** Q8, resolved by RHI-D119, or a measured
cost of the extra queue.

Where queue zero's family has a second queue, the device reserves it for
presents and does not expose it, so a present that blocks, as FIFO may,
delays no submission to queue zero; without one, queue zero's lock covers
the present and P1 measures the delay (RHW6, RHQ1). No owned driver has a
second queue in that family, so the reserved queue is exercised only on
another machine (RHI-D46).

### RHI-D44: An observation raises the watermarks before it returns

**State:** superseded by RHI-D58 (owner, 2026-12-22); first accepted
(owner, 2026-12-21).

RHI-D33 did not say when a watermark is raised. A raise made after the
observation returns lets a `submit` that the program ordered after it, through
its own flag, read the old watermark and omit a wait. The raise is an
atomic maximum made before the observation returns, and the read at a
`submit`'s entry sees every raise that happens before the call (RHQ4).
Queries and waits stay concurrent (RHG3) because the maximum commutes;
they are no longer immutable (oracle 23, L3).

### RHI-D45: Either form of the maintenance extensions is accepted

**State:** accepted (owner, 2026-12-21) · **Revisit:** when every driver
the project supports exposes the `KHR` forms.

The owned drivers under the system Mesa 25.2.6 expose
`VK_EXT_swapchain_maintenance1` and `VK_EXT_surface_maintenance1` and
neither `KHR` form, while Mesa 26.2.5 exposes both pairs on the same
devices (the ninth independent round), so requiring the `KHR` swapchain
extension would refuse every presenter under the system driver. RHW1 accepts
the `KHR` pair or the `EXT` pair; a presenter uses one pair, not a mix.

### RHI-D46: P1's timing legs have criteria

**State:** accepted (owner, 2026-12-21) · **Revisit:** with RHI-D43 and
Q9.

Where a present queue is reserved, a render thread's submission while a
FIFO present blocks stays within twice its unblocked timing, the
comparison RHI-D52 fixes; where none is, the ratio and the owner thread's stall to other windows' events are
recorded as numbers, with the calibration's attempt count and ratios (RHI-D55). The reserved-queue leg needs a device whose queue
zero family has two queues; RADV and lavapipe have one (oracle 23, P1;
testing §5).

### RHI-D47: Destruction decides once whether it parks, and reports it

**State:** accepted (owner, 2026-12-21) · **Revisit:** Q8, resolved by RHI-D119.

A presenter's destruction decides when its native release begins whether
to release or park, and native release calls cannot fail, so no
presenter's state is split. A release that began before the loss was
observed completes, under quarantine too, since it begins only after every
cleanup step is discharged and so after every use of its objects was
observed complete. Destruction reports whether it released, parked or
retained the native state, retained meaning the device was quarantined
when the decision was made, whichever call marked it, so the program knows which windows must stay
alive. An attached presenter releases its old state at its next
reattachment or destruction after the drain, when the drain has
discharged its cleanup, in the order RHI-D53 gives (RHW7, RHW9, oracle 23
F1).

### RHI-D48: Cleanup memory failures are retried three times

**State:** accepted (owner, 2026-12-21) · **Revisit:** a driver whose
memory failures clear after a pause.

RHI-D40's bound is three immediate retries, four attempts in all, without
sleeping: destruction may wait for accepted work, its consuming
submissions' points and its present fences (RHW9), but does not sleep
between retries; a fourth failure reaches RHI-D31. A bound
with a number gives P1 something to inject past (RHW9).

### RHI-D49: Releasing parked state is a quiesced operation

**State:** accepted (owner, 2026-12-21) · **Revisit:** Q8, resolved by RHI-D119.

`releaseParkedPresenters` needs exclusive device access and the
connection's owner thread, so a program whose owner thread also renders
stops its other render threads first, as for `waitIdle`. The debug mode
reports a quiesced operation called while another thread uses the device
(RHG3, RHW7, RHV4).

### RHI-D50: Oracle 23's L3 is backend-neutral and its late read bounded

**State:** accepted (owner, 2026-12-21); its first sentence, on the
intercepting layer, superseded by RHI-D58 (owner, 2026-12-22); the bound on
the late read stands: X's range goes back to the arena through a retiring
allocator at a point every use, a late read included, happens before
(RHG7, RAL10), so a read that point does not cover is outside the
contract ·
**Revisit:** none.

RHQ4 binds every backend, so L3's intercepting layer records every native
submission's waits, Vulkan's, Metal 4's and the mock's alike. A read of
X's earlier value after the observation is clean only before X's range
is returned to the arena; after that it is a use the return did not wait
for, outside the contract (RHG7).

### RHI-D51: A submission's record is published before its native call

**State:** superseded by RHI-D58 (owner, 2026-12-22); first accepted
(owner, 2026-12-21).

The GPU can reach a submission's point before its native call returns. If
the record were written only after acceptance, a concurrent query could
find the point reached, raise nothing, and let a `submit` ordered after it
omit its wait; the reviewer's model shows it in 2 of 10 schedules. The
record is published before the native call and withdrawn on rejection
before the outcome is published; an uncertain submission keeps it. A
record's cover is transitive through its waits, and an observation raises
from the records of the submissions RHQ3 covers at the value it saw (RHQ4,
oracle 23 L3). Its cost falls under slice R2's
measurement of RHI-D33.

### RHI-D52: P1's timing leg is calibrated

**State:** accepted (owner, 2026-12-21) · **Revisit:** with RHI-D43 and
Q9.

RHI-D46's criterion, a 95th percentile against a median, failed with
nothing blocked on every owned driver under back-to-back submission (100 %,
97 % and 22 % of trials). The leg now submits once per frame, waiting for each submission's point
before the next (the measured calibration drained the queue instead), compares the blocked run's 95th percentile
with the unblocked run's, within twice, and passes only after a
calibration does: two runs of 100 calls with nothing blocked, the larger
95th percentile within twice the smaller; a calibration failing three
times makes it inconclusive (RHI-D54; oracle 23, P1).

### RHI-D53: A reattachment releases before it creates

**State:** accepted (owner, 2026-12-21) · **Revisit:** Q8, resolved by RHI-D119.

Vulkan allows a window at most one swapchain that is not retired, some
window systems enforcing it per surface, and the old ones belong to the
lost device,
so the old swapchain cannot be passed as the new one's predecessor. A
reattachment reserves its cleanup memory, releases the whole old native
state, swapchain before surface, then creates the new ones; a failed
creation leaves the presenter detached, making no native call, returning
`deviceLost` and reporting released at destruction, and a later
reattachment tries again. The program reattaches or destroys every presenter before
destroying the lost device (RHW7, oracle 23 F1). Vulkan's text and
`VK_ERROR_NATIVE_WINDOW_IN_USE_KHR` are the evidence, and an owned run
confirms it on Wayland with lavapipe, the old device healthy: a second
swapchain on the same surface fails with that error while the old one is
alive, and succeeds once it is destroyed. The same run accepts a second
surface of the window, with a swapchain on it while the old swapchain is
alive, so Mesa enforces the rule per surface; the swapchain's release is
the required step and the surface's is conservative. Releasing before
creating is the portable order: it holds under Vulkan's per-window text
and under Mesa's per-surface enforcement on Wayland alike. X11 on lavapipe
enforces neither, and RADV did not run on a
window system.

### RHI-D54: P1's calibration is retried

**State:** accepted (owner, 2026-12-22) · **Revisit:** with RHI-D52.

Made as RHI-D52 words it, waiting for each submission's point, the
calibration failed with nothing blocked in up to 2 % of pairs on the owned
drivers: 2, 0 and 0 of 300 pairs on RADV on the RX 9070 XT, RADV on the
610M and lavapipe, and 3, 1 and 6 in an earlier run, with more expected on
a loaded host. One failure is therefore no evidence. P1 makes the
calibration up to three times, stopping at the first that passes, and the
leg is inconclusive only when all three fail (oracle 23, P1). RHI-D66
retries a failed leg the same way.

### RHI-D55: P1 calibrates apart from the leg, reserved queue or not

**State:** accepted (owner, 2026-12-22) · **Revisit:** with RHI-D43 and
Q9.

Where no present queue is reserved, P1 gives no verdict and RHI-D46
records the ratio. The calibration is still made, as RHI-D54 makes it, and
its attempt count and ratios are recorded with the leg's ratio, so a
recorded ratio can be read against the host's own noise. Each attempt
makes two runs of its own, and the leg's unblocked run is made after the
calibration, never taken from it (oracle 23, P1).

### RHI-D56: A barrier chain needs intersecting scopes, as in Vulkan

**State:** accepted (owner, 2026-12-22); its evidence restated (owner,
2026-12-24): the synchronization-validation result, since Vulkan's text
intersects sets of operations, which is ambiguous when no work lies
between the barriers (Q10) · **Revisit:** Q10.

Two barriers chain when the first's `after` stages, with every logically
later stage, share a stage with the second's `before` stages and every
logically earlier one (RHS1); the earlier rule, that the first cover the
second, was stricter than Vulkan's. The eighth independent round's model
found that "cover" rejected 1,118 of 1,476 two-barrier programs Vulkan
orders, and 534 with the stages widened, and never accepted one Vulkan
rejects; synchronization validation was clean on the trace on all three
owned devices. Since the debug mode applies RHS1 as stated (RHV3), the
stricter rule would have convicted legal programs. P3's `Tracker` already
chains by intersection. Oracle 25 holds the trace and its disjoint twin.

### RHI-D57: A native semaphore outlives every batch that names it

**State:** accepted (owner, 2026-12-22) · **Revisit:** none.

Vulkan forbids destroying a semaphore until every batch that names it has
completed (`VUID-vkDestroySemaphore-semaphore-05149`), and the signals of
one batch are unordered, so a reached value does not prove its batch
complete: on llvmpipe a timeline was seen reached while another semaphore of
the same batch lagged in 539 to 703 of 5,000 submissions per run, and never
when the other semaphore was signalled in an earlier batch. The backend
signals any semaphore of its own that a submission signals, a presenter's
render-finished semaphore among them, in a batch before the one that
signals the program's timeline, or defers the timeline's native destruction
until that semaphore is known reached; `destroyDevice` on a live device
waits for every native semaphore the library still owns (RHQ4, RHG4,
oracle 23 L3). This is the part of the eighth round's second finding that
survives RHI-D58.

### RHI-D58: An observation certifies to the host and orders no device work

**State:** accepted (owner, 2026-12-22) · **Revisit when** a measured
workload shows programs omitting cross-queue waits that an optional layer
above the RHI cannot supply.

RHI-D18 and RHI-D33 are reversed. An observation certifies the observed
work's bytes to the host, which may then free, rewrite or reallocate them;
a later submission whose device access conflicts with certified work is
ordered after it only by a barrier on the same queue (RHI-D68) or a wait on
another: several waits listed in `desc.waits`, or a join submission
(RHQ2), which stays available but is not required (RHQ4, RHS5, RHG7). The
per-queue internal timelines, watermarks and records, their publication,
withdrawal and dropping, and the intercepting layer that checked them are
removed, and the cross-queue convenience moves to the retiring allocators
(RHI-D67). Every `submit` paid for that convenience: the eighth independent
round measured the signal and first wait at 5 to 22 % of the native call's
CPU time on both owned GPUs, against the 2 % budget RHI-D33 set, for a
convenience few programs use. The machinery also produced most mandatory
findings since the third round (RHI-D44, RHI-D51, and the eighth and ninth
rounds' findings on batch signals, rejected waits, record drops and frozen
private waits), and a thin waist exposes timeline waits plainly. RHI-D18,
RHI-D33, RHI-D38, RHI-D44 and RHI-D51 are superseded; RHI-D27 and RHI-D50
in part, and RHI-D10's last clause.

### RHI-D59: A pipeline declares the root bytes it reads

**State:** accepted (owner, 2026-12-22) · **Revisit:** Q4.

RHV2 declared what a shader reaches through a root's pointers and slots,
but not the root struct's own bytes, so the debug mode could not report a
CPU overwrite of a root in flight, nor S2 without its shader destination:
the eighth round's model gave no report where one was due in both cases.
A pipeline that reads a root declares the root's byte ranges and the
stages that read each, and each command contributes them as `shaderRead`
(RHV2, RHV3, RHP11); the ninth round's scalar root, read in the vertex
stage after a write published to that stage only, needs the ranges apart
from the stages. A root the GPU wrote still gives incomplete coverage, and
S2's three omissions each have their own expected report (oracle 23).

### RHI-D60: Oracle 23's second reading, on condition

**State:** accepted (owner, 2026-12-22); its condition met (owner,
2026-12-23), as its last paragraph says; the fixtures of RHI-D69 to
RHI-D76 have one classification, the twelfth round's, by a returning reader,
and count as read twice once the other returning reader classifies them, on
the understanding below (owner, 2026-12-24); that second reading is the
eighteenth round's, by a reader of another model family (RHI-D115) ·
**Revisit:** none.

The eighth independent round's frozen table counts as the second reading
of oracle 23's traces, although its reader is of the same model family as
the first, on condition that its differences from the ninth round's
reading are reconciled: S1's access kinds, S2's root, where the error
falls when L3's slot target is destroyed, and whether P1 includes the
observation of a consuming submission. Oracle 23 states the reconciled
readings, and PLAN's Stage 0 item stays open until a reader confirms them
for the traces RHI-D58 rewrote.

The condition is met. The round 8 and 10 reader and the round 9 and 11
reader each confirmed the traces RHI-D58 rewrote, and those the RHI-D56 to
RHI-D68 amendment extended, at `fe248d3cc`, and each agrees with the
reconciliation above; their qualifications, a clause missing for the
traces legal by a wait alone and L3's timeline destroyed while its
`submit` may still run, are answered by RHI-D70 and RHI-D72, and their
fixtures are in oracle 23. Both readers are Claude models and neither is new, so the
two readings are not a new independent pair; the owner accepts them as
the second reading on that understanding, and PLAN's item is ticked.

### RHI-D61: The swapchain names one present mode, and the lock wait is timed

**State:** accepted (owner, 2026-12-22); its timeout read as a budget for
wait requests by RHI-D76 (owner, 2026-12-23) · **Revisit:** Q8, resolved by RHI-D119.

Vulkan's progress bound for an acquire uses the largest minimum image count
of the modes named at swapchain creation, or the surface's generic minimum
when none is named, and a mode's own minimum can differ either way: the
ninth round's model holds two images within RHW2's bound and past
Vulkan's. The swapchain is created with a present-mode list naming only its
mode, the library reads the actual image count after creation, and a
zero-time native acquire that reports the image not ready returns
`timeout` (RHW2, RHW8). Waiting for queue zero's lock, which the cleanup's
resubmissions take, counts against the acquire's timeout; if it uses all
of it, the acquire returns `timeout`, makes no native acquire and keeps the
cleanup outstanding. P1 measures a clean blocked acquire and a contended
retry as separate legs (oracle 23).

### RHI-D62: An observed point makes its submission accepted

**State:** accepted (owner, 2026-12-22); its sentence on the slots and
root bytes read before the native call superseded in part (owner,
2026-12-23) by RHI-D73, which captures only host-known inputs, and
RHI-D72 adds that what the call names stays in use until it returns; the
host-side value it keeps is the maximum of attempted observations (RHQ14)
· **Revisit:** none.

The GPU can reach a submission's point before its native call returns, and
another thread can observe it then. Once any observation has reported the
point reached, the submission counts as accepted, and a failure met or
reported afterwards is a loss after acceptance, which marks the device lost
but never makes the outcome uncertain or rejected, so no observation is
retracted; the rule comes before every other outcome RHQ14 and RHQ16 give.
After a loss the failing `submit` cannot query the driver (RHQ6), so each
timeline keeps on the host the greatest value an observation has reported,
raised by a sequentially consistent atomic maximum before the
observation reads the device's loss mark, while a failing `submit` sets
the mark before it compares its point with that value: either the
`submit` sees the raise and reports `none`, or the observation sees the
mark and returns `deviceLost`, never both a reached point and an
uncertain outcome (RHQ14, RHQ5). The slots and root bytes a submission reaches, and the debug
replay's view of them, are read before the native call, since the host may
rewrite a slot once it has observed the point (RHC2, RHV3). This is what
remains of the ninth round's third finding after RHI-D58.

### RHI-D63: The non-uniform mark sits on the resource operand, and features are enabled

**State:** accepted (owner, 2026-12-22) · **Revisit:** none.

Vulkan's runtime SPIR-V rules (10148–10149) require the `NonUniform`
decoration on the operand that uses the resource, not on the index alone;
the ninth round removed the marks from P1's emulated module but for its two
index sums, and the result still validated. The emulated path's audit
follows each descriptor through access chains, loads, combinations and
copies to that operand, with divergent twins and an index-only mutant
(RHP9, oracle 17). RHB1 and RHB16 list every feature the contract uses,
`vertexPipelineStoresAndAtomics` among them, which Vulkan 1.4 does not
mandate and a vertex-stage `shaderWrite` needs, and the audit of oracle 30
checks that device creation enables each one explicitly (the eighth
round's L-2).

### RHI-D64: A retired extent stays reserved in a shared parent

**State:** superseded by RHI-D71 (owner, 2026-12-23); first accepted
(owner, 2026-12-22).

When two retiring allocators share one parent, the ninth round's
`sibling.d` had both retire one slot: the second saw a live parent extent
and an empty queue of its own, and its collection later freed the slot's
next owner. A retired extent stays reserved in the parent, not live to any
allocator sharing it, until it is collected or abandoned, so a second
retirement or a direct free is refused (RAL10, RAL17, oracle 28). The
ledger's RAL10 row is corrected: P7's `collect` exists, and counts
accepted returns while offering refused ones again.

### RHI-D65: A copy pitch is a whole number of blocks

**State:** accepted (owner, 2026-12-22) · **Revisit when** a consumer needs
pitches between blocks and a repacking path is measured.

Vulkan's copies take a row length in texels, so a byte pitch between whole
blocks has no native form: P1 divides by the block size, and a 1×2 RGBA8
copy at pitch 5 read its second row from byte 4. Such a pitch is a
programmer error the debug mode reports, never repacked; RHC7 states the
block, slice, offset and narrowing requirements (oracle 30).

### RHI-D66: P1's leg is retried, by nearest rank

**State:** accepted (owner, 2026-12-22) · **Revisit:** with RHI-D43 and
Q9.

A leg can fail with nothing blocked: the eighth round saw 3 false failures
in 1,500 legs on the RX 9070 XT, and the ninth a fresh pair at a ratio of
2.63 after a calibration that passed. P1's 95th percentiles are by nearest
rank; a failed leg is made again with a fresh calibration and fresh runs,
up to three times in all, and fails only if all three fail, as RHI-D54
retries the calibration. Each run records its raw ratios, its outliers and
its longest stall, since five stalls of 100 times in 100 samples pass a
nearest-rank 95th percentile (oracle 23, P1).

### RHI-D67: The retiring allocators return the waits for another queue

**State:** accepted (owner, 2026-12-22); superseded in part (owner,
2026-12-23) by RHI-D71: a retiring allocator has one timeline, so it
returns one point, not one per queue, and a returned point proves the
coverage a reuse needs, not native validity (RAL10); and narrowed (owner,
2026-12-24) by RHI-D79: a returned none means only that no unit was
retired or reset there, and by RHI-D82: a returned point proves the
coverage only over a parent nobody else frees into · **Revisit when** a
workload needs last-use points on several timelines per retiring
allocator.

RHI-D58 leaves a reuse on another queue needing a wait on the point of the
bytes' last use, which an allocator forgot once its free took effect. The
retiring allocator (RAL10), which already holds that point, returns with
each extent the waits to add, at most one point per queue, through an
optional primitive, so `allocate` keeps its Phobos signature; the
retiring texture allocator does the same (RHM10); it is the optional
cross-queue layer above the RHI and keeps alive the long-lived timelines,
one per queue, it holds points on. A held point may be replaced by any
later point on the same timeline, which keeps a returned wait within
Vulkan's largest timeline difference: the form of the ninth round's first
finding that survives RHI-D58. RHI-D50's bound on a late read holds
through this layer: a range is retired at a point every use of it, a late
read included, happens before, and a read that point does not cover is
outside the contract (RHG7).

### RHI-D68: On one queue, a barrier orders against earlier submissions

**State:** accepted (owner, 2026-12-22) · **Revisit when** Metal 4's queue
barriers are shown not to give the same order.

Vulkan defines a barrier's first scope over every command earlier in
submission order, which spans the earlier submissions to the same queue,
so reuse on one queue needs a barrier only and across queues a wait
(RHS1, RHS5). This replaces RHI-D10's rule that one queue needs waits too,
makes RAL13's frame ring legal with a barrier, and costs the debug mode a
history per queue across submissions. Metal 4's equivalent, its queue
barriers, is unverified (RHB12).

### RHI-D69: On Metal, the backend closes barrier chains

**State:** accepted (owner, 2026-12-23); narrowed (owner, 2026-12-24) by
RHI-D77: the first barrier of each command buffer takes every stage on
both sides with full device visibility, later barriers are widened by the
widened source stages, and the widening orders more than RHS1, a cost in
time only; and by RHI-D84: later barriers are widened only by the
barriers after the first · **Revisit when** the hazard
corpus has run on Metal, chains and cross-submission barriers included.

Apple documents that a barrier orders work, not other barriers, and that
two barriers combine through a stage they share only when work in that
stage runs between them, so a dispatch writing X, a barrier from dispatch
to blit, a barrier from blit to dispatch and a dispatch reading X, with no
blit between, is ordered by RHS1 and not by Metal; P1's Metal backend
emits one native barrier per call. RHS1 stays the rule for programs, and
RHB12 makes the backend close the chains: it widens each barrier's source
stages by those of the barriers it chains with, which adds nothing beyond
RHS1, carries the device visibility of the barriers absorbed, and gives the
first barrier of each command buffer every source stage, since chains
cross submissions (RHI-D68) and a command buffer cannot know what precedes
it. The tenth independent round's model found 24,944 of 495,248
two-barrier programs RHS1 orders left unordered by a one-to-one mapping,
and none with both rules. The witness and its one-barrier control are in
oracle 25, and the hazard corpus run on Metal, chains and cross-submission
barriers included, gates the Metal backend (R7).

### RHI-D70: A timeline wait orders every later command of its queue

**State:** accepted (owner, 2026-12-23) · **Revisit:** with RHI-D69.

RHS5 ordered submissions by a chain of barriers and waits "with the
visibility RHS1 requires", and RHS1 grants visibility only through a
barrier naming the accesses, so read as stated, S3's reader and L3's second
writer, which wait and record no barrier, were hazards; and "submission
order alone orders nothing" denied a wait's reach into the next submission.
A wait orders the submissions it covers before every command of its own
submission and of every later submission to its queue, in all stages, and
makes all their device writes visible to every device access, Vulkan's
second scope; the host still needs RHS3's barrier (RHS5, RHV3). On two RADV
queues under synchronization validation, a wait alone and a wait in an
earlier empty submission were clean, and no wait and a wait limited to
another stage were reported. S3 adds both cases (oracle 23).

### RHI-D71: Retiring allocators with a clock share no parent

**State:** accepted (owner, 2026-12-23); its refusal extended (owner,
2026-12-24) by RHI-D80 to a parent reached through a combinator and by
RHI-D83 to a space an allocator list creates later, and its
bulk reset given a point by RHI-D79 · **Revisit when** a workload needs
two retiring allocators over one parent and a reservation primitive is
specified.

RHI-D64's "reserved in the parent" state cannot be expressed in RAL2's
protocol: if `isLive` stays true, a sibling's second retirement is
accepted, and if it turns false, the owner's own collection is refused.
The returned waits did not compose either: a retirement by one allocator
was unknown to a sibling that allocated the collected unit, which returned
no wait, in 12,695 of 50,002 grants of the tenth round's model, and an
extent mixing units retired by both lost the later point in the eleventh.
Two retiring allocators with a clock share no parent: building the second
over one the first retires into is refused; this supersedes RHI-D64. A retiring
allocator has one timeline, so one last-use point, and uses on several
queues retire at a join (RAL10, RHM10). While a retired extent is
outstanding, a bulk operation on the parent is refused with no change, also
after abandonment, whose storage stays unavailable: the eleventh round's
`deallocateAll` of P7's bitmap parent handed one slot out twice. A
returned point proves the coverage a reuse needs, not native validity
(RAL10, RHQ3). Oracle 28 holds the refused sharing and the bulk reset, and
R1 implements the refusal.

### RHI-D72: What a submission names is in use until its call returns

**State:** accepted (owner, 2026-12-23) · **Revisit:** none.

RHI-D62 lets another thread observe a submission's point while `submit` is
still in the driver. The debug replay recorded a submission's effects only
once it was accepted, so a dependent submission made on that observation
lacked its predecessor in 3 of the tenth round's 4 schedules, and RHG7 let
the observer reset the pool or destroy a timeline the call may still touch.
The replay enters a submission's effects before the native call and
withdraws them on rejection (RHV3), and whatever a `submit` names, its
pools and the timeline wrappers included, is in use until that call has
returned, even when its point was observed earlier (RHG7, RHC1, RHQ16).
Oracle 23's L3 destroys T once `submit` has returned, and adds a dependent
submission and a pool reset made before it returns. RHI-D104 corrects that
ending: with the dependent submission waiting for T, T stays in use past
W1's return.

### RHI-D73: Data the GPU produces is never read before submission

**State:** accepted (owner, 2026-12-23) · **Revisit:** Q4.

RHC2 and RHV3 had the backend and the replay read a submission's reached
slots and root bytes before the native call, which no snapshot can do for
a root the GPU writes in that submission, in memory with no host pointer:
two executions could reach different slots from identical evidence. Before
the native call the library captures only the host-known inputs that
submission and replay need; for data the GPU produces, a root written by
that or an earlier submission or indirect inputs, it captures the address,
the declared spans, the stages and the provenance, and never reads that
data on the CPU or scans memory reachable from it. Direct reads of declared
root ranges stay exact; traversal through such data is incomplete
coverage, its liveness the program's (RHC2, RHV2, RHV3). This narrows
RHI-D62, whose snapshot read the root bytes; RHI-D59, which never had them
read before the call, stands. S2 adds a root generated in memory the host
cannot map, an unchanged host root and a host root rewritten after an
early observation (oracle 23).

### RHI-D74: Effective stages are the stages the device offers

**State:** accepted (owner, 2026-12-23); narrowed (owner, 2026-12-24) by
RHI-D78: the queue limits the stages too, and access kinds no remaining
stage allows are dropped with them · **Revisit:** none.

RHB8 let the emulated path drop `Stage.mesh` from barriers, and dropping a
stage can remove a chain's only intersection: compute writes, a barrier
from compute to mesh and transfer, a barrier from mesh and compute to the
read, and a compute read are ordered through mesh as named, and not once
mesh is dropped, while a tracker applying the named masks gives the
opposite verdict. A device offers a stage when it supports that shader
stage; a barrier's effective stages are the named ones it offers, taken
before widening and intersection, identically in the tracker and the
backend, and an empty set names no stage (commands section 3, RHB8, RHV3).
On a device without mesh shading that pair is a hazard, and adding
transfer to the second barrier's source orders it (oracle 25).

### RHI-D75: A wait covers the whole prefix of the signalling queue

**State:** accepted (owner, 2026-12-23) · **Revisit:** with RHI-D69.

A signal covers every earlier submission on its queue, whatever timeline
those signalled, Vulkan's first scope of a signal: when queue A writes X
and signals (T, 1), then signals (U, 1) in an empty submission, a wait on
another queue for (U, 1) is ordered after the writer, though no
same-timeline prefix brings it in. RHS5, RHV3 and RHQ4 cover that prefix,
and RHG7's one point per queue covers every use on that queue. The twin
sits beside S3 (oracle 23). Metal 4's equivalent is unverified and joins
RHI-D69's gate.

### RHI-D76: P1's overlap is checked, and the timeout bounds wait requests

**State:** accepted (owner, 2026-12-23); its overlap bounded (owner,
2026-12-24): after each `submit`'s entry or the presenter's taking of its
lock, whichever is later, the present lasts more than twice the unblocked
95th percentile of a call; and counted (owner, 2026-12-24): a `submit`
is overlapped only if the present took its lock first, and a run needs
95 of its 100 calls overlapped; limited (owner, 2026-12-29) to the
blocked run and the wrong-lock mock, the isolated control having no present to
overlap; its rule on elapsed time applied to P1's blocked acquire by RHI-D109
· **Revisit:** Q9.

A present that holds the wrong lock for 50 ticks with a refresh of 16 lets
a one-tick submit that starts at tick 49 pass in 2 ticks, so a long present
alone proves nothing about isolation. P1 records the native present's entry
and exit, each `submit`'s entry and each wait for a lock, starts the
submits near the present's entry, and requires enough overlap left after
each that a mock taking the wrong lock fails; with too little, the leg is
inconclusive. It runs that mock and an isolated control. The acquire's
timeout (RHW2, RHI-D61) is a budget for wait requests, and the elapsed
time is recorded apart, since a driver may round a wait up
(`vkWaitSemaphores`). The leg on a shared queue stays observational
(oracle 23, P1).

### RHI-D77: The first barrier of a command buffer takes every stage

**State:** accepted (owner, 2026-12-24); narrowed (owner,
2026-12-24) by RHI-D84: later barriers are widened only by the barriers
after the first, so they no longer take every source stage through it · **Revisit when** the hazard
corpus has run on Metal, chains and cross-submission barriers included.

RHI-D69's recipe gave the first barrier of each command buffer every
source stage and widened later ones by the stages of the barriers they
chain with, and it fails with three barriers: in one command buffer a
dispatch writes X and a barrier goes from dispatch to blit, and in the next
a barrier from vertex to fragment, a barrier from blit to dispatch and a
dispatch reading X. RHS1 orders the read through the first and third
barriers; the backend widened only the second, whose destination is
fragment, and the third, chaining with nothing in its own command buffer,
stayed from blit to dispatch, so no native barrier covered the pair. With
the last two barriers exchanged, the pair is ordered. Over four stages and
three barriers, the twelfth independent round's model (`metal_split.d`)
found 616,320 of 140,604,544 ordered programs without a guarantee when a
command buffer ends after the first barrier, and widening by the named
rather than the widened source stages lost 81,024 within one command
buffer. The first barrier of each command buffer now takes every stage on
both sides, those `allCommands` names, keeping a `host` destination it
names, with full device visibility, every device write made
available and visible to every device access; every later barrier's
source stages are widened by the already widened source stages of the
barriers it chains with, and it carries the visibility of the barriers it
absorbs (RHB12); the model then loses none. In effect every later native
barrier of a command buffer with a nonempty source takes every source
stage and full device visibility, a cost R7 measures. RHI-D69's rationale is
corrected: the widening orders work recorded between two chained barriers,
which RHS1 does not, a cost in time, never in correctness. The witness and
its control are in oracle 25, in one submission and split over two, and
the split of RHI-D69's witness carries full device visibility on a second
barrier that names no access. This narrows RHI-D69. Nothing ran on Metal:
the evidence is Apple's text and the model.

### RHI-D78: Queues limit stages and access kinds

**State:** accepted (owner, 2026-12-24) · **Revisit:** none.

RHI-D74 took a barrier's effective stages from the device, but RHQ1 also
exposes compute-only and copy-only queues, and Vulkan allows in a barrier
only the stages the command pool's queue family supports (valid usage
09673 and 09674): a barrier from compute to compute and fragment on a
compute-only queue was legal here and invalid natively. Dropping the stage
in the backend alone reopens RHI-D74's defect: compute to fragment and
transfer, then fragment to compute, is ordered for a tracker applying the
named stages and not natively, in 7,168 of 108,032 ordered two-barrier
programs of the twelfth round's model (`queue_chain.d`). Commands section
3 also let a barrier keep an access kind whose stage was dropped, which is
invalid natively (valid usage 03909), with no stage left and with only
transfer left. A barrier's effective stages are the named stages both the
device and the queue of the command buffer's pool offer, and its effective
access kinds those valid in a remaining effective stage, the others
dropped with the stage; the tracker (RHV3) and the backend (RHB8) compute
both identically. RHC10 says which commands each kind of queue accepts;
Vulkan blits need a graphics queue (`VUID-vkCmdBlitImage2-commandBuffer-cmdpool`).
Oracle 25 adds the queue case, ordered once transfer joins the second
barrier's source stages, and the dropped stage with its access kind. This
narrows RHI-D74 and answers the queue-family check of the eleventh round's
fourth finding.

### RHI-D79: A returned none is not proof that no wait is needed

**State:** accepted (owner, 2026-12-24); extended (owner,
2026-12-24) by RHI-D82: a returned point, too, covers only the uses that
ended in a retirement or a reset there · **Revisit when** a retiring
allocator can learn the points of units freed outside it.

Since RHI-D58 a program on another queue relies on the point RAL10 returns
with an extent, but units also become free without a retirement, and none
then hid a needed wait in the twelfth round's model (`no_point.d`): a
`deallocateAll` through the retiring allocator with nothing outstanding in
77,516 of 146,918 grants, a direct free of a live extent in a parent shared
with a user that has no clock in 15,892 of 111,193, and a second retiring
allocator built after the first was destroyed in 15,009 of 97,082; with
retirement only, and with the bulk reset taking a point, none. Oracle 28's
own control, which collected, reset and handed out both slots, took the
first route. The bulk reset of a retiring allocator with a clock takes a
point of its clock's timeline, as a retirement takes one, and records it
for every unit as its last-use point: such an allocator defines no
`deallocateAll`, since RAL3 recognises a primitive by its exact
signature, and its bulk reset is `deallocateAllAt(point)`, refused unless
the clock reports the point reached, its point joining the nondecreasing
order of retirements. For the other two routes, none means
only that no unit was retired or reset here, and the waits are the
program's (RAL10). Oracle 28 follows each route with a reuse on another
queue, and its control takes the reset's point. This narrows the returned
point of RHI-D67.

### RHI-D80: Combinators forward the retirement mark

**State:** accepted (owner, 2026-12-24); extended (owner,
2026-12-24) by RHI-D83 to spaces an allocator list creates later · **Revisit:** with RHI-D71.

RAL10 refused a second retiring allocator over a marked parent when the
retiring allocator's member type showed a pointer, but a retiring
allocator may hold by value a combinator that points to the parent: in the
twelfth round's `hidden_share.d`, two retiring allocators, each over its
own statistics collector of one bitmap, were both built, and
`deallocateAll` succeeded with a retired extent outstanding, which brings
back the tenth round's shared parent and the eleventh's bulk reset; the
control, both holding the bitmap by pointer, was refused. A combinator
over a marked parent defines `retirementMark` by RAL3's exact signature,
returning a mark that claims every marked parent below it, a segregator
over two claiming both; and a retiring allocator with a clock follows its
members recursively through those held by value, claims every marked
allocator it reaches through a pointer, a class reference or a handle, and
does not compile when one such allocator has no `retirementMark`, which
catches `hidden_share.d` without the combinator's cooperation (RAL10). RAL10's sentence that a retiring allocator
otherwise holds its parent by value, so no direct call reaches it, is
corrected: it is false for a combinator that points to the parent. Oracle
28 holds the case. This extends RHI-D71's refusal.

### RHI-D81: A successful native wait is confirmed by the counter

**State:** accepted (owner, 2026-12-24); extended (owner,
2026-12-24): `waitIdle`'s native success is confirmed by every timeline's
counter, a counter above the greatest value handed to the driver is a
loss, and a signalled present fence replaces only a wait for it, RHW5's
observations still preceding the native release (RHB18, RHW9); narrowed
(owner, 2026-12-29) by RHI-D85: the bound on a counter is loaded after the
counter and applied before the maximum of attempted observations is raised
· **Revisit when** a driver is
seen returning success for a wait on a lost device, or Vulkan states what
a counter read returns after a loss.

RHQ4 made a `none` from `waitTimeline` a certificate, but Vulkan lets
`vkWaitSemaphores`, and `vkWaitForFences`, return success because the
device was lost, and a lost device's mapped memory then holds undefined
contents. The loss mark is still clear, since no call has reported a loss,
so RHQ14's operations would count a `submit` accepted, the retire queue
would complete releases before any drain (against RHQ6) and the host would
read undefined bytes: one of four placements of the loss mark in the
twelfth round's `lost_wait.d` gave a false certificate, and none once the
counter is read after the wait. On Vulkan a successful wait counts as an
observation only once the counter, read afterwards, is at least the point;
if it is not, the backend marks the device lost and the wait returns
`deviceLost` (RHQ4, RHQ5, RHB18). A signalled present fence, which has no
counter, still suffices for a presenter's image return and release (RHW9),
on Vulkan's rule that a lost device's work no longer counts as in use; it
certifies nothing about memory contents. F1 injects a wait success below
the point. No driver has been seen doing this, and it cannot be provoked
on the owned devices. No statement of Vulkan was found on what a counter
read returns after a loss, and the rule relies on it reporting no value
the device did not reach.

### RHI-D82: A returned answer covers only what ended here

**State:** accepted (owner, 2026-12-24); extended (owner, 2026-12-29) by
RHI-D86: a point covers a unit only while the unit names the same bytes ·
**Revisit:** with RHI-D79.

RHI-D79 warned that a returned none hides a needed wait when units become
free outside the retiring allocator, and missed the same routes when the
unit already has a point. Slot 0 is retired at 3 and collected; a second
user of the shared parent, one without a clock, takes it, uses it at 8,
observes 8 and frees it; the retiring allocator then hands it out with
point 3, and a user on another queue that waits for 3 races the use at 8.
After a short run nearly every unit has a point, so this is the common
case. The thirteenth independent round's model (`stale_point.d`) gave too
old a point in 22,563 of 67,626 grants when a second user allocates, uses
and frees directly, in 24,993 of 118,775 when the retiring allocator's own
extents are freed directly in the parent, and in 38,437 of 120,936 when the
parent's owner calls its `deallocateAll` with nothing outstanding; with
retirement and the reset with a point only, in none of 121,246. Any
answer RAL10 returns, a point or none, covers only the uses that ended in
a retirement or a `deallocateAllAt` at that retiring allocator; where
anyone else frees into its parent, the waits are the program's, and the
sentence that a returned point proves the coverage the reuse needs holds
only over a parent nobody else frees into. Oracle 28 adds the witness, and
its "each returns none" now holds only for a unit that never had a point.
This extends RHI-D79.

### RHI-D83: A space a list makes later reaches no marked parent

**State:** accepted (owner, 2026-12-24); extended (owner, 2026-12-29):
under a retiring allocator with a clock, a list's spaces reach no
allocator by reference, marked or not, and a list's bookkeeping pointer to
its own spaces is not a shared parent (RAL10, RAL12; the fourteenth
independent round's `late_unmarked.d`); amended (owner, 2026-12-29) by
round 15: the rule holds however the retiring allocator reaches the list,
the search continues through marked allocators held by reference, and
both rules name range allocators, not host allocators (RAL10, RAL12) ·
**Revisit when** a
workload needs a list of spaces over a shared parent without retirement.

A retiring allocator with a clock claims the marked parents it reaches
when it is built (RHI-D80), but an allocator list (RAL12) creates its
spaces later, through a factory. In the thirteenth independent round's
`late_claim.d`, two retiring allocators, each over a list whose factory
makes statistics collectors of one bitmap, were both built; the bitmap's
`deallocateAll` then succeeded with a retired extent outstanding, and the
second allocator was handed the first's retired slot. Every type involved
defines what the rule asks for, so nothing failed to compile. The control,
the same collectors without the lists, was refused. A space a list creates
through its factory must not reach a marked parent by reference, refused
at compile time by the recursive member search RAL10 uses (RAL12), the
simpler of the round's two fixes: the other, a list claiming each space's
parents when it creates the space, would make a request fail on a refused
claim. The rule also refuses such a list where no retiring allocator is
built at all, a list of spaces over a shared parent that carries the mark.
Oracle 28 holds the case as one that must not compile, with its
control. This extends RHI-D80.

### RHI-D84: Later barriers skip the first when widening

**State:** accepted (owner, 2026-12-24); amended (owner, 2026-12-29) by
round 14: the first barrier's destination always includes `host` ·
**Revisit when** the hazard
corpus has run on Metal, its cost included.

RHI-D77's recipe widened every later barrier by the barriers it chains
with, and every barrier with a source chains with the first, whose
destination is every stage: in the thirteenth independent round's
`metal_precise.d`, over 3,000,000 random programs of two to eight
barriers, all 8,998,142 later barriers took every source stage, so a
compute-to-compute barrier after a render pass waited for its fragment
work, which RHS1 does not ask. The first barrier is a native barrier on
work and already orders everything before it against everything after it,
so a later barrier need absorb only the barriers after the first. In RHB12
the first barrier of each command buffer keeps every stage on both sides
with full device visibility (RHI-D77); every later barrier's source stages
are widened by those, as already widened, of the barriers after the first
that it chains with, and it takes their visibility. The model then loses
no ordered pair or visibility over the 3,000,000 programs, nor over
181,512,456 ordered pairs of three barriers, and later barriers with every
source stage fall to 337,125; a mutant giving the first barrier only its
named destination, RHI-D69's, loses 4,451 ordered pairs there and 88,065
over three barriers, so the check can fail. Ordered pairs RHS1 does not
ask for fall only from 1,338,392 to 1,062,188, since the first barrier
causes most of them and still must. Oracle 25 adds a render pass followed
by a compute-to-compute barrier, checking the source stages the backend
emits. Since round 14 the first barrier's destination always includes
`host`, with host visibility, so a chain that reaches the host through it
keeps its visibility (RHB12): the fourteenth independent round's
`host_chain.d` lost 3,261 of 144,178 ordered host pairs and 778 of 37,604
visible ones without it, and none with it, later barriers staying narrow.
Nothing was measured on Metal; the evidence is Apple's text and the
model, and R7 measures the cost. This narrows RHI-D77.

### RHI-D85: The bound is loaded after the counter

**State:** accepted (owner, 2026-12-29); narrowed (owner, 2026-12-29)
by RHI-D87: fences separate the bound from the driver's calls on both
sides · **Revisit when** a Vulkan
driver is seen reading a counter above every submitted value after a loss.

RHB18 made a counter above the greatest value handed to the driver a loss,
and said when that value is recorded, not when a reader loads it. A query
that loads the bound, 7, before another thread records 8 and submits, then
reads the counter at 8, marks a healthy device lost. In the fourteenth
independent round's `bound_order.d`, 1 of 20 interleavings gave a false
loss with the bound loaded before the counter and none with it loaded
after; its `healthy_counters.c`, legal work only, computed a false loss in
1,905 of 1,696,342 queries on an RX 9070 XT, 2,374 of 1,885,544 on a 610M
and 16,481 of 53,203,274 on llvmpipe with the bound loaded first, and in
none of 2,407,302, 2,130,938 and 56,774,752 with it loaded after. RHQ14
also let a bogus value raise the maximum of attempted observations: a
`submit` on that timeline meeting a native memory failure then found its
point passed and returned `none` for work that never ran, in 31 of 35
interleavings. The backend still records the bound, sequentially
consistent, before the native call; a reader loads it, sequentially
consistent, after reading the counter, and applies it before RHQ14's
raise, so a value the bound rejects raises nothing and the maximum holds
only values that passed it (RHB18, RHQ14). The model then gives a rejected
or uncertain `submit` in all 35 interleavings, and RHQ14's guarantee holds
in 70 of 70, where a mutant that compares before it marks breaks it in 3.
F1's race adds both orders and the injected counter during a `submit`
failing for memory. The guarantee holds only on a backend that keeps the
bound, the Vulkan paths; one without it, Metal among them, trusts its
counter reads there, and whether Metal needs a bound is the owner's
call. This narrows RHI-D81.

### RHI-D86: A point holds only while its unit names the same bytes

**State:** accepted (owner, 2026-12-29); narrowed (owner, 2026-12-29)
by RHI-D88: the same bytes for an index count only if nothing else uses
them between · **Revisit when** a workload needs
a list whose factory carves its spaces from a longer-lived heap.

RAL10 records last-use points per unit, and an allocator list (RAL12)
names units by space index and stride, so a space destroyed and made
again can name other bytes at the same offsets. Spaces 1 and 2 stand on
regions R1 and R2 of one GPU heap; both empty and are destroyed, their
regions going back to the factory, and the next space 1 is made on R2. Its
units still carry R1's points, so a user on another queue waits for R1's
last use and races R2's. Every use ended in a retirement at the retiring
allocator, so RHI-D82's exceptions do not cover it. The fourteenth
independent round's `list_backing.d`, running P7's `AllocatorList` and
`BitmapBlocks` with one user and no direct free, found a point older than
the bytes' last use in 4,530 of 54,533 grants when the factory reused a
heap's regions last freed first, and in none with a new heap for each
space or the same region for each index. A last-use point covers a unit
only while the unit names the same bytes (RAL10); a list that drops a
space and makes one again must have its factory give each space memory of
its own, such as a new native heap, or the same bytes for the same index,
which nothing else uses between, and otherwise the waits are the
program's (RAL12). The RHI's texture allocator makes each heap a new
native heap, or gives an index the same bytes each time, which nothing
else uses between, so its points hold (RHM10).
Oracle 28 adds the witness and both controls. This extends RHI-D82.

### RHI-D87: Fences order the bound against the driver

**State:** accepted (owner, 2026-12-29) · **Revisit when** the bound's
litmus test has run on an Arm host in CI, or a driver documents a barrier
around its counter read and its submit.

RHI-D85 made the bound's load sequentially consistent and placed it after
the counter's read. The counter is read by the driver, not by one of the
library's atomics, and a sequentially consistent load orders what follows
it, not a plain load before it; Vulkan leaves host barriers to the
application. On a weakly ordered host the bound's load may take effect
first and read 7; another thread records 8 and submits, the GPU signals 8,
and the counter's read gives 8, so a healthy device is marked lost. The
writer has the same gap when the native submit contains no barrier. The
fifteenth independent round's `weak_bound.d` lost a healthy device in 1 of
20 orders with RHI-D85's edges, and in none of 10 with both sides
ordered; its `weak_codegen.d` showed LDC emitting `ldr; ldar` on AArch64
for that order, and `ldr; dmb ishld; ldar` with an acquire fence. A CPU
litmus test of the bound, run by the author on an Apple M4 Max, gave
without the reader's fence 902 and 658 false losses on macOS, with the
writer's fence absent and present, and 8 and 41 on aarch64 Linux in a VM on
the same machine; with both fences none in 225,400,733 reads on macOS and
277,152,281 on Linux. The writer-side gap was not observed there, and
x86-64 showed none. Experiment P8
([`p8-counter-bound`](../../research/rhi/experiments/p8-counter-bound/README.md))
repeats the test in the shape of `sparkles.base.sync`'s litmus tests, over
its platform policy with a fence added: the weakened policy lost a healthy
device in its first round on both Arm systems and none on x86-64; with
both fences none in about 1.2 billion reads on macOS and 1.3 billion on
Linux; without the reader's fence 180 and 707; without the writer's fence
none. The writer therefore issues a sequentially consistent
fence between recording the bound and the native call that hands it over,
and the reader an acquire fence between the counter's read and the
bound's load (RHB18). The library also issues an acquire fence after a
counter read that reports an observation, before the observation returns,
so the program's reads of memory the observation certifies are ordered
after it without a fence of the program's (RHQ4, RHS3); on the reader's
path that is the same fence. F1 enumerates the reader's two loads, and
the writer's record and call, in both orders unless a fence separates
them. The reader's fence costs no instruction on x86-64 and one
`dmb ishld` on AArch64; the writer's full fence, once per `submit`, was
not measured. This narrows RHI-D85.

### RHI-D88: The same bytes, which nothing else uses between

**State:** accepted (owner, 2026-12-29) · **Revisit when** a workload
needs two lists that share one set of regions.

RHI-D86 accepted a factory that gives an index the same bytes each time.
While the list has no space at that index, the region is back with the
factory, which may lend it to someone else. Two lists take their regions
from one set, index `i` always on region `i`, never lent to both at once:
list A's space 1 is dropped, list B's space 1 uses the region and is
dropped, and A makes space 1 again; its units carry A's old points, or
none, while B used the bytes later. Nobody else frees into either list,
so RAL10's exceptions do not cover it. The fifteenth independent round's
`shared_region.d`, running P7's `AllocatorList` and `BitmapBlocks` with a
modelled point table, one user for each list and no direct free, found a
point older than the bytes' last use in 5,928 of 70,220 grants, 2,635 of
them with no point at all, and in none of 105,946 with a set of regions
for each list. RAL12, RHM10 and RHI-D86 now accept the same bytes each
time for the same index only when nothing else uses them between, and
oracle 28 adds the two-list witness, its fixed-region control taking a
set of regions of its own. This narrows RHI-D86.

### RHI-D89: Locks, atomics and waits come from `sparkles.base.sync`

**State:** accepted (owner, 2026-12-29); narrowed (owner, 2026-12-30) by
RHI-D90: a lock wait blocks the thread, since every call that may take a
lock pins its caller, and by RHI-D92: the arm64 litmus test shows what F1
says, not that each ordering and fence is needed · **Revisit when**
`sparkles.base.sync`'s platform policy gains a fence, or Q11 is decided.

The specification named its locks and atomics without saying what
implements them, while `sparkles.base.sync` already gives the repository `@nogc nothrow` locks whose `.init` is ready,
a timed acquisition and a platform policy over which an interleaving model
and a weakened platform check every ordering. Each lock the library takes
— queue zero's (RHG3, RHI-D36), the reserved present queue's (RHW6,
RHI-D43) and the emulated path's descriptor lock (RHB9) — is
`sparkles.base.sync`'s `Mutex`, held through `Guarded!T` where the data
it guards is contained (SYG3) and bare otherwise, and RHI-D61's and RHI-D76's timed admission, where waiting for queue
zero's lock counts against the acquire's timeout, uses `Mutex`'s deadline
form (SYM3, SYG1; RHG3, RHW2). RHQ14's handshake (the raise, the mark and
the compare), the maximum of attempted observations and RHB18's bound are
written over that library's platform policy (DS12), so that F1 explores
them on its interleaving model, and its weakened platform shows on arm64,
in a litmus test in the style of its oracle 9, that each ordering and
fence is needed. The policy has no fence member today, and the model has
none either; nor would a fence member alone let the model find the
reader's gap, since its sequentially consistent load reads the latest
store, so F1's scenario enumerates the bound's reorderable pairs itself,
while RHQ14's handshake, all sequentially consistent, the model checks
exactly. The RHI needs a fence, a change to `sparkles.base.sync` outside this
specification, and the RHI's experiment defines its own until it exists.
Whether a wait from a fiber should park through `sparkles.base.sync`'s
parker is Q11.

### RHI-D90: The library pins its caller for any call that may take a lock

**State:** accepted (owner, 2026-12-30); narrowed (owner, 2026-12-31) by
RHI-D97: its premise names the program code a call runs, and a call that
runs the program's completions and abandonments pins its caller too ·
**Revisit when** Q11 is decided.

Every wait of `sparkles.base.sync` parks through the caller's parker, so
after RHI-D89 a fiber that finds one of the library's locks held suspends,
and its thread runs other fibers. RHG3 protects a presenter by one thread
at a time and RHW6 checks the owner thread; two fibers on that thread
satisfy both. On the owner thread, a fiber's acquire whose cleanup must
resubmit a consuming submission waits for queue zero's lock behind
another connection's FIFO present and suspends; a second fiber's acquire
on the same presenter finds the same cleanup outstanding and waits too;
both then submit, and one binary semaphore is waited for twice, which
Vulkan forbids. The sixteenth independent round's `fiber_reentry.d`, over
the real `Mutex` and parking lot with a fiber parker of its own and a
model of the presenter's cleanup, consumed one semaphore twice in 200 of
200 runs with a suspending lock wait, and in none of 200 with waits that
block the thread or with the library pinning its caller. The same cause
reaches RHQ16: a destroy on a lost device that waits, blocking its
thread, for a call to leave never lets a suspended fiber of that thread
leave; in the probe the call had not left 500 ms after the lock was free
at 20 ms. And RHG3's quiesced operations ask the program to stop its
other threads, which misses a suspended fiber of its own.

Every RHI call that may take one of RHG3's three locks — queue zero's, the
reserved present queue's and RHB9's descriptor lock — therefore pins its
caller (SYK9) for the whole call, so a lock wait blocks the thread as a
native wait does and no other fiber of that thread runs meanwhile. RHG3's
and RHW6's one thread at a time is then also one call at a time, RHQ16's
destroy cannot meet a suspended fiber of its own thread, and RHG3's
quiesced operations need no rule for fibers. Q11 now covers lock waits as
well as native waits: fiber-aware waiting, unpinning, is decided for
both together. The alternative, one call at a time with a suspended
fiber's call counted, a presenter refusing re-entry and RHQ16's destroy
parking, was rejected: it adds rules for what Q11 decides as a whole.
Oracle 23's P1 adds two fibers on the owner thread calling one presenter
while queue zero's lock is held, and a destroy on a lost device while a
fiber of the same thread waits inside a call, the second fiber readied
then and running only after the call has left. No prototype pins.

The conclusion needs a premise: the library has no other suspension
point. It waits through `sparkles.base.sync` only for these locks; a call
that waits through any other of its primitives pins its caller likewise,
no pinned call waits on a `Condition`, whose code asserts that only its
lock's pin is held (SYK9), and every other wait is native and blocks the
thread (RHG3, RHQ16, RHW6); and the diagnostic callback must not suspend
(RHG2, RHI-D96), so it adds no suspension point either. The rule thus
covers, beyond the lock-taking calls its title names, any call that
waits through another `sparkles.base.sync` primitive. The RHI pins
through `parker.d`'s public `pin` and `unpin`; `sparkles.base.sync`'s
specification states pinning only as an effect of holding a
non-interruptible lock (SYK9), so promising an explicit pin there is a
follow-up for that library, beside RHI-D91's explorer gap, which
RHI-D101 narrows to a follow-up of its own. This narrows RHI-D89.

### RHI-D91: F1 states its preemption bound

**State:** accepted (owner, 2026-12-30); its rule confirmed by the
seventeenth independent round, which measured the explorer's gap
(2026-12-31; the testing page's limits), and extended by RHI-D100: the
real run's search must be complete. Revisited by RHI-D101, which kept the
rule: its revisit condition, that `sparkles.base.sync`'s explorer be
shown to find every order within its bound, was met by that library's
DS31 for the programs its comparison with plain enumeration covers (the
testing page's limits) · **Revisit with** RHI-D101.

F1 says its bound mutants must fail on `sparkles.base.sync`'s interleaving
model. At the model's default preemption bound of 2, the sixteenth
independent round's `f1_model.d` found the mutant without the reader's
fence holding, its search complete; it fails from bound 3 up, while plain
enumeration finds a failing order that needs one preemption. RHQ14's
handshake holds at bounds 1, 2, 3 and 6, and its mutants fail at every
bound from 2 up, the relaxed one from 1.
F1 therefore runs the explorer at a preemption bound no less than the
scenario's length, its number of steps that can be preempted, stated in
the fixture, and each mutant must fail at the bound the real run uses; a
mutant that holds at the run's bound fails the fixture. The explorer
appears to skip orders its bound allows, perhaps through partial-order
reduction combined with a preemption bound, which is not proved; that is
a follow-up for `sparkles.base.sync`, outside this specification, whose
own complete results at bound 2 may be affected. RHI-D101 records the
cause and that library's fix.

### RHI-D92: RHQ14 and R2 take F1's wording for the litmus test

**State:** accepted (owner, 2026-12-30) · **Revisit with** RHI-D87.

RHQ14 and R2's acceptance said the weakened platform shows on arm64 that
each ordering and fence is needed. F1 was corrected and they were not:
no Arm host has shown the writer's gap, and `WeakPlatform` weakens every
ordering at once, so it cannot show that any one is needed. Both now
take F1's claim: the weakened platform and the variant without the
reader's fence must lose a healthy device on arm64, and the variant
without the writer's fence is run and its count recorded. This narrows
RHI-D89.

### RHI-D93: A deadline past the clock's range

**State:** accepted (owner, 2026-12-30); narrowed (owner, 2026-12-31) by
RHI-D99: the check compares the timeout with the room left on the clock
before adding, and a native wait's conversion saturates; narrowed again by
RHI-D164: a Vulkan presenter's lock always has a deadline ·
**Revisit when**
`sparkles.base.sync`'s deadline form saturates on its own.

RHW2 takes a relative timeout to the absolute deadline of `lockUntil`. A
very long timeout added to the clock's reading passes the clock's range
and wraps into the past, and the sixteenth independent round's
`deadline.d` saw `lockUntil` time out at once for `Duration.max` and for
`Duration.max` less a second, behind a lock free after 50 ms. When the
clock's reading plus the remaining timeout would pass the clock's range,
the wait uses the lock form without a deadline, so `Duration.max` waits
and never returns `timeout` at once; such a wait counts as requesting what
the timeout leaves and leaves what remains of it when it returns, which
keeps RHW2's single budget without using it up (RHG3, RHW2).
The clock is `MonoTime`, which `lockUntil` takes. Oracle 23's P1 adds an
acquire with the longest timeout behind a held lock.

### RHI-D94: RAL10's search visits each type once

**State:** accepted (owner, 2026-12-30); narrowed (owner, 2026-12-31) by
RHI-D98: the mark is checked at every reference, and a claim is made for
each parent reached · **Revisit when** the search
needs to tell two members of one type apart.

Since RHI-D89's amendment RAL10's recursive search continues through
marked allocators held by reference, with no end condition, so an
allocator type that points to its own type does not compile: the
sixteenth independent round's `cyclic_type.d` showed it, and the same
search with a list of the types already seen compiles. The search
through members, and through marked allocators held by reference, visits
each allocator type once: a type that refers to its own type compiles
and is searched once, a type seen again adding nothing. Oracle 28 builds
a retiring allocator over a self-referential marked type. No prototype
has the search.

### RHI-D95: Queue zero's lock does not order values

**State:** accepted (owner, 2026-12-30) · **Revisit when** the library
hands out timeline values itself.

RHG3 lets several threads submit to queue zero, and RHQ3 requires each
submission to signal a greater value. If two threads take values of one
timeline and then submit, the lock can admit them in the other order: the
sixteenth independent round's `value_order.d` found 28,969 of 800,000
submissions out of order, each step safe by itself, and none when the
program held its own lock over both steps. The lock serializes
submissions; it does not order the values threads took before
submitting. A program that signals one timeline from several threads
must order taking a value and submitting it, or give each thread a
timeline (RHG3, RHQ3). The rule is older than RHI-D89, which did not
change it.

### RHI-D96: The diagnostic callback must not suspend

**State:** accepted (owner, 2026-12-30); narrowed (owner, 2026-12-31) by
RHI-D97: the callback also must not wait for anything another fiber of its
thread provides, and adds no pin of its own · **Revisit with** Q11.

RHG2's callback runs on the failing call's thread, inside that call,
possibly under one of the library's locks. With `sparkles.base.sync`'s
`Mutex`, a callback that suspends its fiber there, to write a log for
example, is a programming error (SYK9). RHG2 therefore forbids the
callback to suspend its fiber. While the failing call is pinned, as a
call that may wait through `sparkles.base.sync` is (RHI-D90), the
callback also must not wait on a `Condition`, which SYK9 forbids while
another pin is held, and builds with assertions detect either error; in a
call that is not pinned, such as a recording call, which takes no lock, a
suspension is still forbidden but not detected. Calling it with no lock
held was rejected: it means deferring the message past the call that
failed.

### RHI-D97: Program code the library runs

**State:** accepted (owner, 2026-12-31) · **Revisit with** Q11.

RHI-D90's conclusion rested on the library having no suspension point
but its lock waits and the diagnostic callback. A collection, a join and
`releaseAfterDrain` also run program code: the completions and
abandonments RHQ10 lets the program supply, which nothing pinned and
nothing forbade to suspend. The view, the texture and the heap of one
timeline retired at 1, 2 and 3: a first fiber collects at 2 and takes the
first two out of the queue, and the view's completion waits for a
program's `sparkles.base.sync` `Mutex` that another thread holds, so the
fiber suspends; a second fiber of the same thread, as RHG3's one thread
at a time allows, joins 3. The seventeenth independent round's
`release_fiber.d`, on `sparkles:event-horizon`'s scheduler with the real
`Mutex` and a queue written to RHQ10's text, saw in 200 of 200 runs the
heap released before its texture, the join return with a reached release
not run, and the debug check for a release that calls its own queue
blame the second call; in none of 200 with the collection pinned.

Every call that runs the program's completions and abandonments
therefore pins its caller (SYK9), as a call that may wait through
`sparkles.base.sync` already does (RHI-D90):
a collection, a join and `releaseAfterDrain` (RHQ10, RHQ11, RHQ12). A
completion or an abandonment must not suspend its fiber, nor wait on a
`Condition`, which the pin forbids, and a suspension or a `Condition`
wait there is a programming error, which builds with assertions detect.
The `Condition` ban is a new restriction, which follows from the pin
(SYK9): an unpinned collection let a completion on a plain thread wait on
a `Condition`, such as one waiting for room in a bounded queue. Neither
a release nor the diagnostic callback may wait for anything another fiber
of its own thread provides: in a pinned call the pin blocks the thread, so
that fiber never runs, and the round's probe saw a callback wait on a
`Semaphore` a second fiber would post never woken in 300 ms, with nothing
reported (RHQ10, RHG2). RHI-D90's premise, and RHG3's, RHQ16's and RHW6's
"a call in progress is never a suspended fiber", now name the program
code a call runs.

The callback adds no pin of its own. A call during which only the
diagnostic callback may run, such as a recording call, stays unpinned:
pinning it would forbid the callback a `Condition` wait on a plain thread,
which RHI-D96 keeps, and would put a pin on the recording path RHG3 keeps
free of locks. There the narrower rule of RHG2 holds: the callback must
not suspend or wait for another fiber of its thread, and a suspension is
forbidden but not detected. F2 adds the collection's witness and a
completion that suspends, caught by assertions. This narrows RHI-D90.

### RHI-D98: The search checks every reference and claims every parent

**State:** accepted (owner, 2026-12-31) · **Revisit when** the
compile-time search needs to tell two members of one type apart.

RHI-D94 let RAL10's search add nothing for a type seen again, in the
wording the sixteenth independent round proposed. But whether a type is
allowed depends on how it is reached: an unmarked bitmap held by value is
legal, the same type held by pointer is not. A fallback allocator holding
one bitmap by value and then a shared one by pointer compiled, and two
retiring allocators over it shared the bitmap: the first retired a unit
whose point was not reached, a reset of the bitmap was accepted, and the
second was handed the same unit. The same wording made one claim for two
parents of one marked type, so a second retiring allocator over the other
parent was accepted (the seventeenth independent round's `seen_types.d`,
the search as a compile-time function, no prototype having one).

At every pointer, class reference or handle the search reaches, it checks
the mark first, so an unmarked range allocator reached by reference
refuses the build however often its type was seen; "each type once"
decides only whether the search enters a type's members. Claims are made
for each marked parent reached, not for each type, so two parents of one
marked type are two claims. The claims follow values, not types: a
member of a type seen before is still claimed through, and only a parent
this search has already claimed is not entered again, which ends a cycle, since
one can
run only through references. RAL12, which follows a list's space type as
RAL10 follows members, inherits both. Oracle 28 adds the fallback of one
bitmap by value then a shared one by pointer, which must not compile,
two parents of one marked type, both claimed, and two statistics
collectors of one type held by value, each over its own marked parent,
both claimed. This narrows RHI-D94.

### RHI-D99: No timeout conversion wraps

**State:** accepted (owner, 2026-12-31); what P1's case of about 584 years
shows corrected by RHI-D109, and the converted value cut to a slice by
RHI-D159 · **Revisit when**
`sparkles.base.sync`'s deadline form saturates on its own.

RHI-D93's rule was right, but P1 tried only `Duration.max`, which a wrong
check passes. `MonoTime` counts nanoseconds on Linux, so a sum with the
clock's reading can wrap past the clock's range into the near future: in
the seventeenth independent round's `far_timeout.d`, a timeout of about
584 years timed out after 10 ms behind a lock free after 50 ms, with no check
and under the check that the sum lies before the reading alike. The
native acquire has the same trap: that timeout converts to about 10 ms of
nanoseconds.

The deadline check compares the timeout with the room left on the clock,
its range less its reading, before adding, and never the sum with the
reading (RHG3, RHW2). The conversion to a native wait's nanoseconds, the
cleanup's and the native acquire's, saturates at the largest value each
native call accepts, for the acquire below `UINT64_MAX` when forward
progress cannot be guaranteed for the surface, which Vulkan then forbids
(VUID-vkAcquireNextImageKHR-surface-07783). P1 adds the timeout of about
584 years, observed through the timeout arguments a test build records
(RHQ9). This narrows RHI-D93.

### RHI-D100: F1 requires a complete search

**State:** accepted (owner, 2026-12-31); tightened by RHI-D101: the
search must be exhaustive (`Strategy.exhaustive`), since a PCT run also
reports itself complete · **Revisit with** RHI-D91, RHI-D101.

F1 set the explorer's bound but not that its search finish.
`sparkles.base.sync`'s explorer stops at its execution limit
(`maxExecutions`, 500,000 by default) and reports the search incomplete
(`complete` of `ModelReport` false) without a failure, so a mutant could
hold only because the search stopped. The real run of F1 must report its
search complete, and an incomplete search fails the fixture, as that
library's `exploreAll` already asserts.

### RHI-D101: F1 keeps its bound rule over the corrected explorer

**State:** accepted (owner, 2027-01-01); its author-side review
(`rhi-review-author-side/d101-round-1.md` to `d101-round-4.md`) retitled
it from "the explorer's bound is sound", scoped the guarantee to the
programs DS31's comparison covers, and added the requirement that F1's
search be exhaustive, as following from RHI-D100's intent, the paragraph
on what F1's verdicts still rest on with its follow-up, and the third
revisit trigger · **Revisit when** F1's scenario grows past what an
exhaustive search at its own length completes within the execution limit
the fixture states (`maxExecutions`), when `sparkles.base.sync` revises
DS31, or when its follow-up below is delivered.

The seventeenth independent round measured the gap RHI-D91 left open:
over 400 random programs of three threads, the explorer at bound 2
missed an outcome that plain enumeration at bound 2 finds in 293, and at
a bound of the program's length missed none; with partial-order
reduction turned off in a copy, over 100 of them, none was missed at any
bound (`explorer_diff.d`). The cause was the reduction, which dropped a
backtrack point its preemption bound did not allow. For a race whose
reordering the bound does not allow, `sparkles.base.sync` also
backtracks at the last schedule node at or before it where the schedule
switched threads, or at the first node, which costs no further
preemption (bounded partial-order reduction,
[DS31](../base/sync/decisions.md#ds31-bounded-partial-order-reduction)).
`sync.model.DPOR.matchesBoundedEnumeration` compares the explorer with
plain enumeration of the bounded schedules over seeded random programs at
bounds 0 to 3, and `sync.model.DPOR.aRaceOverTheBoundBacktracksEarlier`
keeps the smallest programs that dropping the backtrack point misses.
For the programs that comparison covers, sequentially consistent loads
and stores, an exhaustive search that completes has run, up to the order
of independent operations, every schedule with at most its stated number
of preemptions, and its verdict holds for that bound and no other
([oracle 1](../base/sync/testing.md#oracle-1-the-interleaving-model)).

RHI-D91's rule is kept unchanged: F1 runs the explorer at a preemption
bound no less than the scenario's length, stated in the fixture, each
mutant must fail at the bound the real run uses, and the run must report
its search complete (RHI-D100). RHI-D101 tightens RHI-D100 in one way:
the real run explores exhaustively (`Strategy.exhaustive`, the default
of `ModelOptions`' `strategy`). A randomized (PCT) run also reports its
search complete when its runs finish, and it has not run every schedule
within the bound. The rule costs little at F1's size. In the author-side
review of this decision (`rhi-review-author-side/d101-round-1.md`), the
sixteenth independent round's `f1_model.d`, run against the explorer
with DS31, found every mutant failing from bound 1, and its largest
search, at bound 6, completed in 251 executions. F1 is the ordering
check RHB18's argument depends on.

The rule removes only the bound's interaction with the reduction: at a
bound no less than the scenario's length the bound cuts nothing. A
mutant's failure is an order the explorer found and needs no complete
search. The verdicts that must hold still rest on the explorer's
partial-order reduction being right for whatever F1's scenarios use
outside the comparison's scope. As the sixteenth independent round
modelled them, the handshake uses a compare-and-swap, and the bound uses
a relaxed store and load of the GPU's counter, a step that runs only if
a load saw the submit, and three locations; no probe modelled F1's
scenario for the maximum. Neither DS31's comparison nor the seventeenth
round's measurement covers these. That is a follow-up for
`sparkles.base.sync`, outside this specification: extend
`sync.model.DPOR.matchesBoundedEnumeration` to the operations and shapes
F1's scenarios use (read-modify-writes, relaxed loads and stores, steps
conditional on a load, more locations), or offer an exhaustive strategy
without the reduction, which the explorer does not have (`Strategy` has
only `exhaustive` and `pct`), for F1 to check its verdicts against.

### RHI-D102: RHI-D4's account of the original is corrected

**State:** accepted (owner, 2027-01-02) · **Revisit with** RHI-D4.

RHI-D4 gave three reasons against the original's presentation, checked
here against `sebbbi/NoGraphicsAPI` at `ffd9f2ab`. One holds, one is
wrong and one is overstated.

- **Holds: one device cannot serve two windows.** The window is in the
  device description: `DeviceDesc.window` is a `void*` holding an `HWND`
  on Windows or a `CAMetalLayer*` on Apple, and null makes a headless
  device
  ([`NoGraphicsAPI.hpp` L463](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L463)).
  The swapchain's format, colour space and image count sit beside it
  ([L464–L466](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L464-L466)),
  the swapchain is changed through the device
  ([L704](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L704)),
  and the device destroys it
  ([`NoGraphicsAPI.cpp` L1059–L1065](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1059-L1065)).
  With one `window` per description, and acquisition naming no window
  ([L715](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L715)),
  one device cannot serve two windows.
- **Wrong: a device that owns its window loses it with the device.** The
  device does not own its window; the header requires that "the
  window/layer must outlive the device"
  ([L460](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L460)):
  the application owns it. What goes with the device is the swapchain.
- **Overstated: its swapchain policy cannot present on Wayland.** The
  policy is not what stops the original there, because the original does
  not present on Linux at all. Its README says that
  "Linux currently supports headless use"
  ([README L12](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md?plain=1#L12)),
  and `create_device` returns `unsupported` for a window on any Vulkan
  platform but Windows
  ([`NoGraphicsAPI.cpp` L1720–L1723](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1720-L1723)).
  Its one opaque handle has no room for a Wayland surface, which needs the
  display connection beside it. Its swapchain code also refuses a surface
  whose extent is not fixed
  ([L2335–L2337](https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L2335-L2337)),
  as no Wayland surface's is, so P6 found that a port presenting on
  Wayland still fails
  ([P6](../../research/rhi/experiments/p6-present/README.md#what-was-surprising)).

RHI-D4's choice is unchanged: a presenter per window, beside the device,
built on `sparkles:vulkan-wsi`. Its reasons, restated, are that the
window belongs to the application, not the device; that a swapchain held
as device state goes with the device, while RHI-D16 keeps the presenter
and its window through a loss and rebuilds only the native surface and
swapchain when the presenter is reattached (RHI-D53); that one opaque
window handle cannot name a Wayland surface; and that a device in the
original serves one window.

### RHI-D103: Only a parent without indirections is restored from a copy

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a parent that holds a pointer and has no `deallocate` is
worth binding.

RAL11 restored "a parent made of plain values" from a copy, and RAL4's plain
value excludes destructors, postblits, copy constructors and assignment
operators, not pointers. A one-unit parent that keeps its top behind a
pointer is such a value: the eighteenth independent round's witness,
`rollback.d`, restores the copy and finds no unit free, where an explicit
`deallocate` frees it, in debug and optimized builds alike. The copy
restores only a parent that is copyable and holds no indirection, which is
the test P7's `bound.d` already makes; any other parent takes the extent
back, or the binding does not compile (RAL11, oracle 28). State kept in a
global or behind an index shows in no type, so it is forbidden to an
allocator without indirections rather than detected. "Plain values" keeps
its RAL4 meaning everywhere else.

### RHI-D104: A waited timeline is in use until its waiters are observed

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** none.

Oracle 23's L3 ended by calling both a reset of W1's pool and a destruction
of T legal once W1's `submit` had returned, in a trace where a second
submission waits for T. Vulkan forbids destroying a semaphore until every
batch that refers to it has completed
([`VUID-vkDestroySemaphore-semaphore-05149`](https://docs.vulkan.org/refpages/latest/refpages/source/vkDestroySemaphore.html)),
a batch that only waits for it included. RHG7 already put a timeline in use
by the submissions that wait for it, but read as if a satisfied wait ended
the use; it says that the use lasts until the waiting submission is observed
complete. RHQ16 covers the calls, and RHQ4 the semaphores of the library's
own. L3 separates the pool from the timeline and keeps a negative at each
boundary. S3 names each submission's queue, since a wait serves every later
submission to its queue (RHI-D70): a reader placed after B on B's queue
inherits B's wait, and the case meant to be a hazard is ordered. This
corrects the last sentence of RHI-D72's account of L3.

### RHI-D105: The portable profile

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a painter needs a format, a pair or a state the profile
leaves to a query, or R7 measures Metal against it.

Nothing decided which formats, copies and raster states work everywhere, so
two implementers could differ and both be right. [Section 5 of the
specification](./SPEC.md#_5-the-portable-profile) decides, from Vulkan's
required support and Apple's feature tables, and takes the smaller promise
where they differ. P1's `api.d` and P2's painter were the starting point, and
each thing kept from them was checked against both:

- **Formats.** P1 declares 47 and P2 uses seven. RHG9 requires those seven,
  which both APIs guarantee, with an integer and a depth format. Vulkan
  requires neither filtering nor blending of `rgba32Float`, and Apple7 does
  not filter it, so both are queried. Vulkan requires one of two
  depth-stencil formats, and Apple GPUs have only the 32-bit one, so a
  program asks which.
- **Copies.** P1 has no copy between textures. Vulkan copies between formats
  of one size, Metal only between equal formats, so the contract is equal
  formats. P1's comment on regions, "offsets/extents align … except at mip
  edges", lets an offset use the edge exception, which Vulkan does not:
  RHG10 gives it to extents alone.
- **Blits.** Metal 4 has none, so its backend draws one, which samples the
  source while it renders to the destination; hence one subresource cannot be
  both. Vulkan's classes and filters hold on both. An illegal pair poisons
  the command buffer in every build, since the check is two table reads and
  its alternative is a driver's undefined behaviour. A linear blit of part of
  a level may read one texel past the region or clamp, because Vulkan allows
  both.
- **Front face.** With `CullMode.counterClockwise`, P1's Vulkan backend flips
  the native front face, and its Metal backend keeps counter-clockwise and
  culls front faces. Both remove the same triangles, but the triangles left
  use the front stencil state on one and the back state on the other. The
  front is the counter-clockwise side whatever is culled.
- **Blend constants.** P1 and P2 have none. Metal starts an encoder at zero
  and Vulkan keeps what was set last, so every pass starts at zero.
- **Primitive restart.** Metal documents a new primitive at the all-ones index
  and no way to turn that off, and P1's Vulkan backend enables no restart, so
  a 16-bit index of 65,535 is a cut on one and a vertex on the other. The
  contract forbids
  that index.
- **Stage `transfer`.** P1 lowers it to Vulkan's copy stage alone, which
  covers no blit and no clear; RHB2 names the whole transfer stage.

The tolerances are Vulkan's for conversion. For blending and filtering no
source gives a bound a test could use, so one value further is chosen, which
RHI-D239 replaces for blending. R2's and R7's runs of oracle 32 check both
backends against values a CPU computes, not against each other. A multisampled
texture, a view in another format, a copy of a depth-stencil texture and a
format outside the table stay out of the profile until a consumer asks.

### RHI-D106: Metal splits a copy whose pitch is too wide

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R7 measures a workload that copies with such pitches.

RHC7 allows a row pitch of up to 2^31 − 1 bytes, and oracle 30 passes one of
2^31 − 4. Metal limits a native copy's row pitch to the pixel size times the
largest width its texture type allows, 65,536 bytes for `rgba8Unorm` on
Apple7, and P1's Metal backend passes the pitch through. Reporting Metal's
limit would take from Vulkan programs what Vulkan gives them, and repacking
needs a staging copy. The Metal backend instead records one native copy per
row of blocks, or larger pieces where they fit (RHB19): no byte is moved
twice, and the cost falls only on copies no native command can express.

### RHI-D107: Debug history belongs to the heap's bytes

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R3 measures how fast the history of a streaming run grows.

RHV3 forgot a range's entries when the object holding it was destroyed. In
L1 that is the old texture, destroyed by the collection that frees its
bytes, and with it went the delayed read the new texture's initialization
must wait for: the case L1 exists to catch became clean. The history is now
kept for the bytes of the heap. A texture's destruction drops its handle and
its subresource state, and its accesses stay until a later write over all
their bytes is ordered after them, or the heap is destroyed. That bounds the
history by the accesses nothing later covers, and a new heap starts with
none, which L1's control checks.

### RHI-D108: A missing initialization is an API error

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHM8.

RHV5 wanted a hazard for every broken corpus variant. The alias scenario
without its `initializeTexture`, migrated to the rules as revised, keeps the
barrier between the old texture's write and the new one's first copy: every
pair is ordered, and a hazard there would name a conflict that does not
exist. What is wrong is RHM8's rule, a programmer error, which RHV8 calls an
API error. Each broken variant records the kind it owes. RHV4 listed only
reads before the initialization, though RHM8 forbids every use, writes,
clears and load operations included; it lists them all.

RHV4's sentence on destruction put "on a live or a lost device" after two
cases. A use by pending or recorded work is an error on a live device only,
since a loss lifts it (RHG4, RHQ8); destroying a parent before its child is
one on both (RHI-D25). The cases are two entries, each with a lost-device
twin in oracle 9.

### RHI-D109: P1 checks the waits requested, not the delay

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D76 and RHI-D99.

P1 required window 2's present to be delayed by at most the timeout window
1's acquire was given, and RHW6 promised it. RHW2 promises less: the budget
bounds the waits the call requests, a driver may round one up, and nothing
bounds when the owner thread next runs. P1 now checks what the library
controls, the waits requested and that no lock is held across the native
acquire, and records the delay, as RHI-D76 does for the contended retry.

P1's timeout of about 584 years was to prove that the native conversion
saturates. It passes the largest native value by 9,999,985 ns, and the lock
is held 50 ms, so the remainder ends 40,000,015 ns below that value: a
correct conversion does not saturate there, and one that did would ask for
more than the budget leaves. The case keeps its purpose for the lock and
checks the exact remainder. Saturation is checked at the conversion, with
remainders that still overflow, under both caps of the acquire
(VUID-vkAcquireNextImageKHR-surface-07783) and beside remainders that fit.

### RHI-D110: An unmapped failure to prepare a present fence loses the device

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** Q8, resolved by RHI-D119.

RHW9 rejected a submission for any failure to reset its present fence, the
lease held. Vulkan lists three failures of `vkResetFences`: out of device
memory, `VK_ERROR_UNKNOWN` and `VK_ERROR_VALIDATION_FAILED`
([refpage](https://docs.vulkan.org/refpages/latest/refpages/source/vkResetFences.html)).
RHQ14 makes the last two a loss, reported as uncertain, and a loss ends the
lease, so one failure had two outcomes. Only the memory failure rejects,
which leaves the lease for a retry. An unmapped one marks the device lost,
with the one outcome RHQ14 already gives unmapped results, uncertain, though
nothing was submitted: a fourth outcome, rejected with a loss, would need
callers to handle a case whose remedy is the same new device. F1 crosses the
results with cancellation.

### RHI-D111: Each acceptance line says where it runs

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a device with a copy-only family, or with a second queue in
queue zero's, joins the configurations.

Several checks could not run where the plan put them. The system Mesa 25.2.6
offers the `EXT` maintenance pair alone but none of RHB1's three extensions,
so no R2 device could be created there to present with that pair; the pinned
26.2.5 is the driver of R2 to R5, with the `KHR` pair hidden, and the system
Mesa is R2's refusal case. No owned device has a copy-only family or a second
queue beside queue zero's. And every owned driver reports `UINT64_MAX` as its
largest timeline difference, which no legal value exceeds. Testing's table
says, per check, what is native, what is a model or a mock, and what is
hidden.

A check that only a model ran is evidence about the library's rules and not
about a driver, so a slice records it as such and its native case as
unavailable, never as passed. The shared-queue leg gives no verdict, and a
present blocks for the compositor's reasons, so an inconclusive record
completes it; requiring an overlap nobody can induce would hold R5 on a
measurement that decides nothing. The errors of RHV4 that need a presenter
move from R3 to R5, where the first one exists.

### RHI-D112: The range-allocator protocol has one table of prototypes

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R1's combinators need another primitive.

RAL3 detects a primitive by its exact signature, but the signatures were
spread over the page, and RAL3 rejected results by `ref` while RAL10 and
RAL18 asked for two. RAL2's table gives every prototype, and RAL3 names the
two exceptions. Eleven come from P7's `extent.d`, `alignment` and `allocate`
included, and `deallocateAllAt` from RAL10. P7 has none of the other six, so
they are chosen here: `space` returns the extent; `isLive` is a `bool`,
since RAL17 leaves no unknown answer; `freesInAnyOrder` is a method, so that
one check detects every row; the marks are returned by `ref`, as RAL10 and
RAL18 say; and the last-use point is `lastUsePoint`, a value on the clock's
timeline, as the points P7's `Retiring` takes are, with zero, which no
submission signals (RHQ3), for none. It answers for the last extent handed out
or
grown, so the allocator keeps one word and not a table of live extents.

### RHI-D113: A timestamp's stage is a lower bound

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a backend can report the stage a time was taken at.

RHC9 called a time "at the selected stage", which no API promises: Vulkan may
write it at any logically later stage, and Metal's in-pass marker may include
later related work. RHC8 therefore promises a time no earlier than the stage's
completion, and tests check which selections are accepted and that no stale
time is read, never which stage a time fell in.

Three things follow. Section 3 lets every queue offer `host`, but host work is
no command, so it is never selectable. Vulkan takes one native stage, so a
grouped stage lowers to its last one, the only choice that bounds the whole
group; `depthStencilTests` is thus `LATE_FRAGMENT_TESTS`. And the bound covers
the earlier commands of one command buffer: Vulkan's reaches back in
submission order, but Metal's document speaks of the command buffer alone
([writeTimestamp](<https://developer.apple.com/documentation/metal/mtl4commandbuffer/writetimestamp(counterheap:index:)>)).

### RHI-D114: A lease outlives its generation

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** Q8, resolved by RHI-D119.

RHW5 forbade new leases on a retired generation and did not say what becomes
of one already held. It stays the program's until presented or discarded, and
it may be presented: Vulkan allows presenting an image acquired from a retired
swapchain until the present reports out of date
([vkQueuePresentKHR](https://docs.vulkan.org/refpages/latest/refpages/source/vkQueuePresentKHR.html)),
and releasing one
([vkReleaseSwapchainImagesKHR](https://docs.vulkan.org/refpages/latest/refpages/source/vkReleaseSwapchainImagesKHR.html)).
Forcing a discard would drop a finished frame at every resize.

A lost surface cannot be restored, and it is destroyed only after its
swapchains (VUID-vkDestroySurfaceKHR-surface-01266), each only after the uses
of its images (VUID-vkDestroySwapchainKHR-swapchain-01282). Rebuilding
therefore waits for the surface's leases, and an acquire says so rather than
blocking on the program's own lease. Vulkan would accept a present to a lost
surface and answer that it is lost; the library refuses it, since a program
that holds such a lease has already been told.

Vulkan states its progress bound for one swapchain's image count and for the
images "currently acquired", without saying from which swapchain. The library
counts the current swapchain's alone and, to be safe under the wider reading,
never asks for an unbounded native wait while it holds an older image.

### RHI-D115: Astra's reading of oracle 23 counts as an independent one

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the fixtures that have fewer than
two readings.

The eighteenth round classified every trace of oracle 23 at `3af473450`. Its
reader, astra, is a GPT-6.3 model and wrote none of the earlier rounds, so it
is not a returning reader, and it is the first that is not a Claude model. It
counts as
one reading: a second for a fixture the returning reader had classified, the
first for RHI-D97 to RHI-D101's. It agreed with the text on S1, S2, S4, S5, L2
and F2. Where it differed, the text was changed:

| Trace                   | Astra's reading                                                       | Settled by                                                             |
| ----------------------- | --------------------------------------------------------------------- | ---------------------------------------------------------------------- |
| S3                      | the negatives hold only if C inherits no earlier wait from its queue  | RHI-D104, which names each submission's queue                          |
| L1                      | the overlap must still be reported after the old texture is destroyed | RHI-D107, which keeps the history with the heap's bytes                |
| L3, its end             | T cannot be destroyed while a later batch still waits on it           | RHI-D104, which keeps T in use until every batch naming it is observed |
| F1, the fence reset     | an unmapped failure loses the device instead of rejecting             | RHI-D110, which gives each native result one outcome                   |
| P1, the blocked acquire | the timeout does not bound the other window's delay                   | RHI-D109, which records the delay and checks the waits requested       |
| P1, 584 years           | what the lock leaves fits the native range, so nothing saturates      | RHI-D109, which checks saturation at the conversion                    |
| P1, the `EXT` pair      | the verdict needs a device that meets RHB1                            | RHI-D111, which hides the `KHR` pair on the pinned Mesa                |

The rewritten fixtures have no reading of their new text, and PLAN's Stage 0
counts them as owed.

### RHI-D116: Each slice has its own gate

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a slice fails for a defect its verdict passed.

One gate held every slice until the whole specification was accepted, so a
question about Metal's presenter delayed the range allocators, which depend on
nothing of it. A slice now starts once the independent reviewer's verdict
clears it by name with the slices it depends on. The owner delegated the
acceptance of scope, boundaries and requirements to that verdict on
2027-01-02; Stage 0's item for it stays unticked until the verdict is given.

### RHI-D117: Destruction discards the leases still held

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program needs destruction to refuse while it holds a lease.

RHW9 did not say what destroying a presenter on a live device does to a lease
the program holds. Vulkan allows no swapchain to be destroyed before the uses
of its images are complete, and an acquired image's semaphore is still to be
consumed, so the lease cannot be ignored. Destruction discards it, as the
program could have a moment before: refusing would make every shutdown path
find its leases first, for the same native calls.

The memory reserved at creation has to cover it. An acquire asks for an image
while the presenter holds no more than the swapchain's bound, so one swapchain
has at most the bound plus one held at a time; leases of retired generations
add to that without a limit of their own (RHI-D114). Each rebuild therefore
reserves for its new swapchain beside what the older leases still need, and a
program that keeps leases across many resizes meets `outOfMemory` at a
rebuild, where it can act, and never at destruction. What a failed reservation
leaves usable is
[RHI-D131](#rhi-d131-the-reservation-is-settled-once-the-images-are-counted)'s.

### RHI-D118: A scissor may be empty

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R7 measures an empty scissor on Metal.

The profile refused an empty scissor. A scissor is what a painter has left
after intersecting its clips, and disjoint clips leave nothing, so an empty
one is an ordinary answer. P2's painter computes that intersection too, drops
what it would draw there before recording it, and clamps a negative size to
zero, so none of its frames passes one; a painter without that test should not
be broken by it. Vulkan's valid usage allows an extent of zero
(VUID-vkCmdSetScissor-x-00595 to offset-00597 bound only the offset and the
sum), and Apple's pages do not say what one does, so the Metal backend skips
the draw. A skipped draw runs no vertex shader, whose writes Vulkan would
make, so those are left unspecified.

### RHI-D119: One presentation contract, with a part for each backend

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a slice finds a rule that binds the wrong backend.

Prototype P9 put P1's Metal backend in front of a `CAMetalLayer`, and its
[proposed contract](../../research/rhi/experiments/p9-metal-present/README.md#proposed-contract-for-q8)
resolves Q8. RHW3, RHW4 and RHW7 hold on Metal, and RHW1, RHW2, RHW5, RHW6,
RHW8 and RHW9 hold by other means. Each now states the common rule first and
what each backend adds after it. A separate Metal page would have let the two
drift, and a program is written against the common part. The result types are
one set, with the values Metal never returns named, so the same code handles
both.

The presentation outcome called "presented" is _enqueued_ on every backend: no
API here reports that a frame was shown, and P9's presented handler ran before
the GPU had finished when the display slept. Three things in the common part
are narrower than before. A lease is promised as a colour target, and as a
copy source on request, no longer as any texture, since a layer's textures
allow no more by default. `invalidArgument` for an impossible extent is an
acquire's result. And a zero timeout never waits, on both.

What the earlier presentation decisions become on Metal:

| Decisions                                                     | On Metal                                                                   |
| ------------------------------------------------------------- | -------------------------------------------------------------------------- |
| RHI-D16, RHI-D39, RHI-D47, RHI-D49, RHI-D109                  | as they are                                                                |
| RHI-D21                                                       | the outcomes hold, with the exits of Metal's table (RHI-D123)              |
| RHI-D26, RHI-D31, RHI-D40, RHI-D48, RHI-D110                  | nothing to apply to: no cleanup is submitted and there is no present fence |
| RHI-D36, RHI-D37                                              | as they are; the acquisition thread is the library's (RHI-D120)            |
| RHI-D41, RHI-D61                                              | the bound is `maximumDrawableCount`, over every generation                 |
| RHI-D43, RHI-D46, RHI-D52, RHI-D54, RHI-D55, RHI-D66, RHI-D76 | Vulkan's: no present queue, and `present` is not a queue operation         |
| RHI-D45                                                       | Vulkan's: no maintenance extension                                         |
| RHI-D53                                                       | release before create holds, on one layer                                  |
| RHI-D81                                                       | Vulkan's; a point on Metal is a shared event's value                       |
| RHI-D93, RHI-D99                                              | the deadline rule holds for the wait for the acquisition thread            |
| RHI-D114                                                      | a lease outlives its generation; no surface is lost                        |
| RHI-D117                                                      | the leases' drawables are released, and nothing is submitted               |

Beyond P9's text, RHW1 refuses a 32nd presenter on a device, since the SDK
header of `MTL4CommandQueue` allows a queue 32 residency sets, and looks a
window up in the library's own record as well as at the layer's `device`, which
a detached presenter leaves unset. P9 inferred that a window may close while
its state is parked; no run closed one during a loss, so RHW7 keeps the window
alive on both.

### RHI-D120: A library thread calls nextDrawable

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** `CAMetalDisplayLink` or a timeout parameter replaces the
thread, or the visible run shows what bounds the layer's drawables.

[`nextDrawable`](<https://developer.apple.com/documentation/quartzcore/cametallayer/nextdrawable()>)
blocks for up to a second and takes no timeout, so a program's shorter timeout
needs another thread to make the call. P9 kept timeouts of 1 to 4 ms to within
15 % of their length with one, and a request that outlived its acquire served
the next. The layer's own timeout stays on, because without it a thread could
block for ever and a destruction that joins it would too.

The thread does nothing else. That keeps RHG2 and RHG3 as they are for the
program: no callback runs on a thread it did not start, and the acquire's wait
pins its caller like a wait for a lock (RHI-D90, RHI-D97).

`nil` means an invalid layer, a full pool after a second, or no memory, and
the call does not say which, so an acquire asks again, as RHI-D133 says, and
then returns `timeout`.
An invalid layer may answer at once; the pause before each retry keeps that
from spinning. P9 saw no `nil` and had no such pause: the 1 ms it starts at
and the 16 ms it ends at, one refresh at 60 Hz, are chosen here.

### RHI-D121: The layer changes only between requests

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** Apple documents setting a layer's properties during a
request, or the visible run shows a resize held up by one.

P9 set `drawableSize` while `nextDrawable` was running on the other thread and
saw no fault, but Apple's pages promise nothing about it. The presenter
therefore waits for the outstanding request first. In P9's session a request
took about 8 ms, so a resize is late by a refresh; on a layer with no free
drawable it can be late by the layer's second, which the program sees as
`timeout`, its older leases still presentable. The size is read back because
the layer kept its old one, silently, for 0 × 0 and for 20000 × 20000.

### RHI-D122: Nothing leaves between the drawable's wait and its signal

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a run shows what a queue does with a drawable wait nobody
follows by a commit.

Apple asks for `waitForDrawable` before the commit, one `signalDrawable` after
it, and `present` last. P9 found the order unguarded: leaving the signal out,
signalling twice and presenting twice were silent under API validation, and
signalling after `present` crashed. What a wait with no commit behind it does
is not documented and was not run, so RHW4 makes it impossible: what can fail
comes first, and the four calls follow without an exit, a loss included. An
empty submission commits an empty command buffer for the same reason, which no
run has tried.

The queue's completion event is signalled after the drawable's signal. P9's
backend signalled it before, so its drain did not cover that last operation.

### RHI-D123: A drawable is kept only while nobody else keeps it

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the visible run measures reuse of a presented drawable.

A drawable that is submitted, and released without a present, is handed out
again at the next request while the GPU still writes it, in every recorded run
of P9, and no validation layer reported it: Metal 4 keeps nothing a command
buffer uses alive. So the presenter keeps it until its point is observed.
After `present` the system keeps it, and the presenter must not, or it starves
itself of drawables.

That second half was recorded only with the display awake, where a presented
texture did not come back in 15 requests before its submission ended. With the
display asleep the presented handler ran 0.6 ms after the submission at the
median, whose job took 40 ms, so the system may let go of a drawable early
there, and no run shows
whether it then hands the texture out. RHW2 therefore refuses to lease a
texture whose last submission is not observed complete, however it came back;
on an awake display the check costs a comparison.

### RHI-D124: A Metal layer offers FIFO and immediate

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** Q9, or the visible run.

[`displaySyncEnabled`](https://developer.apple.com/documentation/quartzcore/cametallayer/displaysyncenabled)
on is FIFO and off is immediate; nothing in the layer replaces a waiting frame
by a newer one, so mailbox is `unsupported`.
[`maximumDrawableCount`](https://developer.apple.com/documentation/quartzcore/cametallayer/maximumdrawablecount)
takes 2 or 3 and throws an exception at another number, which the presenter
must therefore refuse first. The layer's textures allow copying from them only
on request, since Apple gives a cost for it. P9 ran all four combinations of
the two settings at 120 frames a second and could not tell them apart.

### RHI-D125: A visible run gates the macOS default

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the run is recorded.

Every run of P9 was made with the Mac's screen locked. No drawable had a
`presentedTime`, no `nil` was seen, and the layer handed out more drawables
than its maximum, so nothing there shows a frame on a screen, a full pool or
pacing. The contract's shape does not rest on those, and R7 can build and
fault-inject the presenter without them. Making Metal what macOS users get
does, so RHB14 keeps the Vulkan backend as the default until the run of oracle
33 has passed on an unlocked, visible session
([RHI-D134](#rhi-d134-the-visible-run-has-to-pass)).

### RHI-D126: A viewport lies within the render area

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a painter needs a viewport larger than its target.

RHG13 let a viewport have any positive size, and Vulkan does not: its width,
height and edges stay within limits that differ between devices
([`VkViewport`](https://docs.vulkan.org/refpages/latest/refpages/source/VkViewport.html)),
32,768 pixels on one owned driver and 16,384 on the other. Clamping would move
every vertex, so the program has to keep the rule. One within the render area
needs no limit of its own, since Vulkan requires the viewport limits to cover
the largest attachment a device can make. P2's painter, P1's tests and P3's
harness set the whole target, and the reference canvas and its effect chain the
target or a rectangle of it, so nothing that runs today is refused.

Reported limits would have allowed more: a viewport past the edge scales a
scene without changing its vertices. Nobody asked for it, and it would bring a
query into the profile.

Two rules beside it were loose. A texture copy has one extent for both sides,
as Vulkan's and Metal's copies do, and only a blit scales. And the combined
depth-stencil format is not copied (RHG9), so a test reads the stencil through
a pass that tests it.

### RHI-D127: A broken variant never runs on a driver

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHV5.

Oracle 4 ran the corpus's broken variants, and the eligibility rules let them,
on the ground that a missing barrier is a race and breaks no other rule. A
race is enough: Vulkan's memory model requires that an application's execution
has none
([data race](https://docs.vulkan.org/spec/latest/appendices/memorymodel.html#memory-model-access-data-race)),
and a program with one has no defined result on any driver. Passing acceptance
cannot rest on a run that the API forbids. Every broken program therefore
takes the library's real path up to a hook before the native call, on every
backend, and the correct twins alone run.

Nothing a slice accepts is lost: the debug mode reports before the native call
(RHV3), and the driver's part was only ever to corrupt or not. P3's measured
corruption stays as the reason the corpus exists. A layer's own liveness is
shown by an error it reports while recording; GPU-assisted validation reports
only from running work, and no check here makes it report.

### RHI-D128: A use by a submit in progress is reported

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHG7 or RHQ16.

RHG7 keeps what a `submit` names in use until the call returns, even when its
point was observed before. RHV4 listed only uses by pending submissions and by
recordings, and no reset of a pool, so the same program was wrong by one page
and unreported by the other, and two checkers could both claim to conform.
RHV4 now lists every hold RHG7 names, on a live device, for a pool's reset as
for a destruction. Two holds on one object are still one mistake at one call,
so they
give one report.

### RHI-D129: A texture's free takes its views

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program wants a view to outlive its texture's free.

RHG4 requires a texture's views to be destroyed before it, and RHM10 left open
by whom. A program cannot queue its own view's destruction beside the
texture's free: the retiring allocator also collects inside `allocate` and
`expand` (RAL10), so an allocation can destroy the texture while the retire
queue has yet to run the view's release. Nor can it destroy the view at once,
which the reader may still use. So the free takes every view that is left, and
the allocator destroys them with the texture, in RHG4's order.

L1's negative placed the initialization without naming its queue. On the
queue of the join that retired the texture, the join's own waits already order
both readers before it, and the "missing" wait is redundant. The negative now
runs on a queue that never waited, and the redundant case is a clean one of its
own; S3 had the same flaw (RHI-D104). The case with both readers on one queue
names the barrier RHM9 asks for.

### RHI-D130: The end of a lease ends its recordings' holds

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHG7 or RHI-D117.

RHC2 keeps an attachment alive until the pool that recorded it is reset, and
RHW9 lets a discard, and a presenter's destruction, give the image back at
once. A program that recorded a pass on a lease and then closed its window
broke the first rule by using the second, and a destruction that waited for
the program's pool could wait for ever. The lease's end now lifts the hold of
recordings nobody has submitted, on that lease's handles alone, and the
recording is good only for discarding. The mistake left to make is submitting
it, which is the ended-lease error RHW2 already had.

### RHI-D131: The reservation is settled once the images are counted

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D117.

RHI-D117 reserved a new swapchain's cleanup memory first and promised that a
failure leaves the old state usable. The size is not known then:
[`vkCreateSwapchainKHR`](https://docs.vulkan.org/refpages/latest/refpages/source/vkCreateSwapchainKHR.html)
makes at least the images asked for and may make more, and a surface need not
state a maximum. By the time the count is read, naming the old swapchain has
retired it. So the reservation has two steps, and the promise holds for the
first alone. The second fails only for a driver that makes more images than it
was asked for and a host out of memory at that moment; the unused swapchain
goes, older leases keep their rights, and later acquires recover (RHI-D139).

Capping what the presenter acquires at the smaller reservation would have
avoided the second step, and would also have changed the bound of RHW2 into
one that depends on the host's memory.

### RHI-D132: Metal has one queue and no event wait

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** Apple documents a wait between queues that cannot expire, or
one whose expiry keeps the work behind it from running or reports the loss
before it runs.

Apple's page on
[`MTLEvent`](https://developer.apple.com/documentation/metal/mtlevent) says
that "wait commands can time out", and that those "that time out in an
`MTL4CommandQueue` unblock subsequent work in the queue". It gives no length,
and no exception for a wait whose signal is already committed. A consumer on
one queue could thus read what a long producer on another has not written, and
the point it signals would certify work still running. Neither the SDK's headers
nor the page on `MTLSharedEvent` adds a guarantee. No such expiry has been seen
on the project's Mac, and a run that sees none proves nothing.

With one queue the danger has no place. Every point a program can wait for was
signalled by earlier work of the same queue, which a barrier orders without
waiting for an event. Nothing in the contract needs a second queue: a device
may have one, lavapipe does, and presentation is on queue zero. What is lost
is overlap between queues, which no painter here uses; on RADV a synthetic
frame gained a third from it ([Q7](#q7-split-barriers-and-events)), and on
Metal nothing was measured.

The alternative was to keep the queues and confirm each named point on the CPU
before committing the work that depends on it. That makes `submit` block for as
long as the producer runs, and needs its own rule for loss and for drawables.
The older command queue ends the command buffer with an error when a wait
expires, which is safe and is not Metal 4. A statement by Apple that fits the
revisit line lifts the limit; a measurement can only confirm the danger.

### RHI-D133: One answer ends one request

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D120.

RHW2 had the acquisition thread ask again by itself after a `nil` while an
acquire waited. Three schedules then never end: a resize waits for a request
that the thread keeps renewing at a size the layer refuses; an acquire below
the bound keeps asking while the one drawable that could answer is the
presenter's own, its submission long complete; and an acquire without a limit
waits through a loss. Each answer, `nil` included, now ends its request, and
the acquire, which knows the size, the bound, the loss mark and its budget,
decides on the next after looking at all four, and at the points, again. P9's
helper retried inside one acquire and looked at the points only on entry and at
the bound.

The text also had a reattachment's wait release an answer that "no GPU work
uses", while RHW2 knows of a texture handed back early. Such an answer is kept
like any drawable of a running submission (RHI-D141). And a reattachment,
unlike a
destruction, keeps the thread, so only a destruction joins it.

### RHI-D134: The visible run has to pass

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the run is recorded.

RHB14 changed the macOS default once a visible run was "recorded", so a run
that showed a wrong frame would have changed it too. Oracle 33 now says what
passes, and only that changes the default. The conditions are those a user
would notice, a frame missing or wrong on the screen, a window that stays
blank after it returns, a validation error; the grid of plain colours makes the
comparison survive the display's colour conversion. Pacing and the layer's
bound are measured and not judged, since the contract promises neither
(RHI-D124, [Q9](#q9-present-mode-and-pacing)). The two seconds are chosen here,
twice the longest time Apple gives one request.

### RHI-D135: A subsumed access needs no report

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHV3.

RHV3 asked for a report of every unordered pair and also let an access leave
the history once a later write over its bytes is ordered after it. Then a
reader on a third queue races both, and the history can name only the second.
The promise is narrowed rather than the history kept: nothing is missed, since
whatever races the subsumed access and comes later races the write that
subsumed it, over the same bytes, and a fix of that pair, a wait for the
later write, orders the earlier one too. For that the covering write has to be
certain: an exact one, of a submission that was not rejected. Keeping both
would make the history
grow with every overwrite, which is what subsumption is for (RHI-D107).

### RHI-D136: Two readings at 3f83c2ff7, and what they corrected

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the owner wants a second reading that is blind, or the next
round classifies the rewritten fixtures.

Two readers classified at `3f83c2ff7` the fixtures of oracle 23 that were newer
than their last reading: astra, a GPT model, in the nineteenth round, and a
Claude model, each writing its answers before seeing the other's. They count as
the two readings oracle 23 asks for. The limit is that the second was not
blind, and neither was the first: the page states a verdict in the sentence
that defines each trace, so a reader sees the answer with the question. The
owner **may** overrule the count.

Both agreed with the page, or differed only in a word, on the first column. The
second was wrong or open, was rewritten, and has no reading of its new text:

| Trace                       | Two agreeing readings                                                                                                  | Rewritten, unread                                                |
| --------------------------- | ---------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------- |
| S3                          | every case                                                                                                             | none                                                             |
| L1                          | that the old accesses outlive the texture; the new heap's control                                                      | the queues, the one-queue barrier and the view (RHI-D129)        |
| L3, its end                 | what is legal                                                                                                          | the reports, and the third negative (RHI-D128)                   |
| F1                          | the fence reset with no cancellation, or one during or after the call; the rules for the explorer (RHI-D100, RHI-D101) | a cancellation before the call                                   |
| F2                          | the fibers (RHI-D97)                                                                                                   | none                                                             |
| P1, waits                   | the blocked acquire, the held lock, the 584 years, the conversions                                                     | the cap each call records, with an older image held              |
| P1, leases                  | out of date, a rejected present, a discard, the known lost surface                                                     | a lost surface as the answer to an old lease                     |
| P1, destruction             | the consuming submissions and image returns                                                                            | a kept recording (RHI-D130), the two-step reservation (RHI-D131) |
| P1, the lock and extensions | the reserved and the shared queue, the `EXT` pair, neither pair                                                        | how the mixed pair is made                                       |

Three of the page's verdicts were wrong: a job whose admission has closed makes
no present call, whatever a reset would have returned (RHQ11); a lost surface
retires the generation that replaced the old one too (RHW5); and L1's missing
wait was not missing on every queue.

Stating each verdict apart from its definition would let the next reading be
blind. It was not done here: the traces are running text whose verdict is often
the clause that says what the case is, so parting them is a rewrite of the
fixtures, which would need readings of its own.

### RHI-D137: A lease starts initialized

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHM8 or RHI-D130.

RHM8 asks for an `initializeTexture` before any command attaches a texture,
and nothing exempted a lease's. A debug mode that applied the rule reported
every correct frame, and one that took each acquire for a fresh texture
reported none; nor did any clause say who orders two leases of one image.
The presenter does both. It alone knows when an image comes back and what used
it last, and it already moves the image between the window system's state and
the one rendering uses, which is where an initialization belongs. So the
program clears and presents, with no command and no wait for the image's sake.

The contents are unspecified, as after any initialization: a swapchain
promises nothing of an earlier frame. Within the lease nothing is special. The
presenter cannot know that the program copies what it drew, so that copy needs
its barrier like any other.

### RHI-D138: No native end for an ended lease's recording

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D130.

RHI-D130 lets a program end a recording whose lease ended under it, so that a
window closed in the middle of a frame is no error. On Vulkan the lease's view
may be gone by then, and a command buffer that is not pending becomes
[invalid](https://docs.vulkan.org/spec/latest/chapters/cmdbuffers.html#commandbuffers-lifecycle)
when an object it uses is destroyed, while
[`vkEndCommandBuffer`](https://docs.vulkan.org/refpages/latest/refpages/source/vkEndCommandBuffer.html)
requires one that is recording. What ending it returns is RHI-D145's. The
native call is left out on every backend:
nothing could run the result, and freeing or resetting is all Vulkan allows an
invalid command buffer. Keeping the views until the pool is reset would bring
back the wait RHI-D130 removed.

What a `submit` of such a recording returns stays undefined, as for any
programmer error. Its tests check the one report and that nothing reached the
driver.

### RHI-D139: Recovery waits for the old swapchains

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the drivers are seen to accept a second swapchain beside a
retired one.

RHI-D131 let the next acquire create a swapchain that names none while an old
lease kept its retired swapchain alive. Naming a retired swapchain is invalid
([`VkSwapchainCreateInfoKHR`](https://docs.vulkan.org/refpages/latest/refpages/source/VkSwapchainCreateInfoKHR.html),
01933), and for a null old handle
[`vkCreateSwapchainKHR`](https://docs.vulkan.org/refpages/latest/refpages/source/vkCreateSwapchainKHR.html)
requires `VK_ERROR_NATIVE_WINDOW_IN_USE_KHR` while the window "is already
associated with a Vulkan swapchain", without excepting a retired one. So the
presenter cannot count on that creation, and waits until the window has no
swapchain at all.

The wait costs nothing in the ordinary case, where a live swapchain is named
and replaced at once. It needs a failed creation with a lease held, and there
the program has a frame in hand to present or discard. The answer is `timeout`,
which every program already handles by asking again, and not `outOfMemory`,
which would say that something failed anew.

### RHI-D140: Waits are filtered before a barrier is placed

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** Apple says that an array may hold more than one suspended
pass's segments, or R7 measures what the extra call costs.

RHB20 told the backend to do nothing for a wait on an initial value and, two
paragraphs on, to commit a barrier for an empty submission that waits. The
answer depended on which question was asked first. The waits that cover no work
are now dropped first, for a submission and a present alike.

A barrier buffer ahead of a suspended pass also broke a rule of the platform.
The documentation of
[`commit(_:options:)`](https://developer.apple.com/documentation/metal/mtl4commandqueue/commit%28_%3Aoptions%3A%29)
says of an array that holds such a pass: "ensure that the first command buffer
only suspends, and the last one only resumes", with every one between doing
both. P1 appended a readback to the segments and nothing complained, which is
weaker than the text. Recording the barrier in the first segment's own command
buffer, before its render encoder, was the other way. It cannot follow the
waits: that buffer was ended before the `submit` that names them, so it would
have to hold a full barrier always, needed or not. A `commit` call of its own
keeps the array as Apple asks and serves a pass with work before or after it
as well, and the
[barrier](https://developer.apple.com/documentation/metal/mtl4commandencoder/barrier%28afterstages%3Abeforequeuestages%3Avisibilityoptions%3A%29)
is defined over work "committed to the same command queue", not over one
array. Each call has its own feedback, and the points are signalled after the
last, so nothing else notices the division.

### RHI-D141: One disposition for all that a teardown holds

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D133 or RHQ15.

RHW7 released a late drawable whose texture nobody used, whatever the state of
the device, while RHQ15 forbids releasing any native object of a quarantined
one. A rule for each kind of answer also gave four cases for a destruction
before the drain. The state of the teardown now decides, and the answer
follows it with everything else the presenter holds. Quarantine wins, since
its promise has no exception for an object that happens to be idle; parking a
free drawable costs nothing, for its layer is parked beside it and grants no
other. Only a live or a drained teardown releases, and there a drawable in use
differs from a free one in nothing but the wait for its submission.

### RHI-D142: History waits for the outcome

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D72 or RHI-D135.

A submission's effects enter the history before its native call, so that a
thread that has seen its point finds them (RHI-D72), and a rejection takes them
back. Between the two a third submission can replay. If the first covered an
older write, the third found only the covering one; the rejection then removed
the pair it had reported and put the older write back too late for anyone to
look, and a real hazard went unseen. Entries are now kept until the outcome is
known, and a pair that depends on it is judged then. Nothing waits in the
usual case: the outcome follows one native call later, and a reached point is
an outcome by itself.

### RHI-D143: What the tests may hold and probe

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D127.

Three checks asked for something the test hooks did not offer. L3 resets a pool
and destroys a timeline while a `submit` is in progress, and a captured
`submit` came back at once: RHQ9 now lets a test hold one on either side of its
native call. Oracle 9 wants validation's verdict on a recording that is illegal
natively, which a run on a driver may not be given: the captured calls go
through the layer alone, over a dispatch table that ends in the test.
And oracle 20 asked for a deliberate error per tool while recording, which a
tool that instruments shaders cannot report:
[Metal Shader Validation](https://developer.apple.com/documentation/xcode/validating-your-apps-metal-shader-usage)
joins Vulkan's GPU-assisted validation as having none.

The traces never said whether host tracking is on, and without it every
submission that touches mapped memory adds a report of incomplete coverage.
They run with it on, as the corpora do, and a trace that expects such a report
says so.

### RHI-D144: Two readings at f69af2362

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the fixtures named open here.

Astra and a Claude model classified at `f69af2362` what RHI-D136 had left
unread, each before seeing the other's answers and neither blind, as there.
No variant's legality was in dispute, between them or with the page. What they
settled, and what the answers to that round rewrote since:

| Trace                       | Two agreeing readings                                                                                                                       | Rewritten since, unread                                               |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------- |
| S3                          | the host barrier after the read                                                                                                             | none                                                                  |
| L1                          | every case, with the setup both readings assumed and the page now states: an upload ordered by barriers, so a third report in each negative | none                                                                  |
| L3, its end                 | the one report of each negative, and the clean twins                                                                                        | none; the page names the second queue and the hold both readings took |
| F1                          | a cancellation before the call, and one during or after it                                                                                  | none                                                                  |
| P1, waits                   | the cap of each call, and the exact remainder                                                                                               | none                                                                  |
| P1, leases                  | each answer to an old lease, a lost surface among them                                                                                      | the first use of a lease (RHI-D137)                                   |
| P1, destruction             | the order of a kept recording's report and holds                                                                                            | what makes it clean (RHI-D137), and its open twin (RHI-D138)          |
| P1, the reservation         | the first failure, and who owns what after the second                                                                                       | the acquires after the second, and after a failed creation (RHI-D139) |
| P1, the lock and extensions | how the mixed pair is made                                                                                                                  | none                                                                  |

The third report is the one point on which the two first differed: astra had
named the readers alone and called them a minimum, and with a setup that an
earlier wait already ordered the upload would indeed not be reported. Both agree
on the setup as it is written now.

### RHI-D145: An ended lease's recording ends like any other

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D138.

RHI-D138 had `end` succeed whenever the lease ended while the recording was
open. Two legal programs met that promise and another rule at once: one whose
earlier command had exhausted the pool's reservation, which RHC11 reports at
`end` and nowhere before it, and one whose lease ended because the device was
lost, for which RHQ6 knows no exception. Only the native call is special, so
RHI-D138 now says that alone and the result is that of any `end`: the loss
first, then the saved error, then success.

The same reason covers what is recorded between the lease's end and `end`. A
draw that names nothing of the lease would still be a native call on an invalid
command buffer, so it is dropped, and is no error: the program may be in the
middle of a frame when its window goes. On Metal the native encoding is then
still open when the pool is reset, and
[an allocator serves one open command buffer](https://developer.apple.com/documentation/metal/mtl4commandbuffer/begincommandbuffer%28allocator%3A%29)
until it is ended, so the pool ends it.

### RHI-D146: A test asks no more of native calls than the requirement

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D140.

RHB20 lets a backend that emulates suspended passes put everything in one
`commit` call or divide it, while oracle 18 demanded one call of it and oracle
33 the division that only native suspension needs. Either way a valid backend
failed. The exact calls are now asked of native suspension alone; of an
emulated pass, what both groupings share.

Every oracle that compares native calls was read against its requirement for
the same fault, and three more were found. Oracle 30 wanted one native copy at
Metal's row limit, where RHB19 asks only that each copy stay within it. Oracle
25 wanted a later barrier to name `transfer` alone, where RHB19 has it name the
stages of the backend's blits too. And it wanted a later barrier not to widen
by the first, which RHI-D84 decided and R7 measures, and which RHB12 had left as
something the backend need not do; there the requirement was the one to correct.

### RHI-D147: A stated result is a live device's

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHQ5 or RHQ6.

RHI-D145 repaired one promise of a result that forgot the loss. The pages on
presentation, recording and submission were then read for others. An acquire for
a window with no area was `paused`, and one at the bound of the program's
leases `timeout`, with no word on a lost device; an empty submission "must be
accepted", though it can fail for memory; a wait returned `none` for a point
long reached and `deviceLost` on a lost device, with no order between the two;
a join ran the releases that were due, lost device or not; a poisoned buffer's
`submit` gave its saved error, and a rejected one could be submitted again,
poisoned or not. RHQ5, RHQ6, RHQ12 and RHC11 already decided every one of them,
so nothing new is asked: the loss comes before any other result, except
RHW6's refusal of a wrong thread, and each place now says so or points to where
it is said.

### RHI-D148: No real image behind a captured present

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D127 or RHI-D143.

A broken variant that ends in a present is captured before its submission, and
nothing said what became of the present. It cannot be real:
[`vkQueuePresentKHR`](https://docs.vulkan.org/refpages/latest/refpages/source/vkQueuePresentKHR.html)
waits for a semaphore whose signal must have been submitted (03268), and the
signal was captured. Nor can the image then be returned, as a captured device
submits nothing again. So no real image is acquired for such a variant: its
window system is a stand-in, and the presentation it reports, enqueued, is the
fixture's choice and no statement about a driver. The correct twin runs over
the real one.

The same hooks let a test withhold a present fence's status or a point, the two
proofs the recovery of RHI-D139 waits for, in either order. Its wait for
fences joins RHW2's budget and conversions, whose lists had been written before
there was one.

Which image an acquire grants is the window system's choice, so P1 disposes of
each lease alike and takes the first image that comes back, which N images
yield within N + 1 grants.

### RHI-D149: Two readings at 0c81037b3

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `0c81037b3` the three parts of P1 that
RHI-D144 had left unread, each before seeing the other's answers and neither
blind. They agree with each other and with the page on every case it printed:

| Trace                        | Two agreeing readings                                                                                      | Added since, unread                                                                                          |
| ---------------------------- | ---------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------ |
| P1, a lease's first use      | clean after a discard and after a present, and one hazard without the barrier                              | a copy as the first access                                                                                   |
| P1, a kept recording         | the clean end and reset, the one report of a stale `submit`, the holds that stay                           | the end after a failed command and after a loss, commands after the lease's end, a recording after the reset |
| P1, recovery                 | each failure's owner and result, the `timeout` while a lease or a proof is missing, the order of step four | the proofs in the other order, the recovery after a discard                                                  |
| P1, results on a lost device | none                                                                                                       | the three acquires (RHI-D147)                                                                                |

They differed once, on whether a real present could follow a captured frame.
The reading that it could not is the one Vulkan's valid usage supports, and
RHI-D148 adopts it. How the same image is reached, which object a destruction
names and what the stand-in covers were made definite without changing a
verdict, and need no new reading.

### RHI-D150: Every failure has a named value

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with the library's error type.

RHC11 had a command past the pool's reservation return "the error" at `end`,
and no page said which. One backend could report `outOfMemory` and another
`invalidArgument`, and a program that makes its pool larger and records again
on the first would give up on the second. A full table of heaps (RHM5) is
already `outOfMemory`, so a full reservation is too, wherever RHG8 has one.

Every place that said "the error", "fails" or "is refused" without a value was
then read, and each now names one or points to where it is named:

| Place                                                                                 | Value                                                                                                      |
| ------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| a request past a reservation (RHG8, RHC11)                                            | `outOfMemory`                                                                                              |
| a native call that fails while recording (RHC11)                                      | as RHQ14 maps its result                                                                                   |
| a texture description no heap memory fits (RHM7)                                      | a size and an alignment of zero, and null                                                                  |
| a descriptor write (RHD3)                                                             | `outOfMemory`, the driver's limit on views or samplers included; any other native failure as RHQ14 maps it |
| a workgroup size the binary contradicts (RHP4)                                        | null, as for any binary RHP1 refuses                                                                       |
| `waitIdle` when the driver's wait fails (RHQ6)                                        | `outOfMemory`, or `driverError` for any other failure                                                      |
| a native timeline wait that fails (RHB18)                                             | as RHQ14 maps its result, like a failed counter read                                                       |
| a retirement the queue cannot hold, a collection whose query fails (RHQ10)            | `false`; what the query returned                                                                           |
| a present fence's reset that fails for memory (RHW9)                                  | `outOfMemory`                                                                                              |
| a creation that fails in the recovery's last step or a reattachment (RHW5, RHW7)      | `outOfMemory` for memory; what a presenter's creation returns                                              |
| a mailbox asked of Metal (RHW8)                                                       | `unsupported`                                                                                              |
| a free, a retirement, a bulk reset or an `expand` refused by a range allocator (RAL5) | `false`                                                                                                    |

The values are the prototypes' where they have one: a full retire queue, a
refused free, and the zero size of a texture the device cannot make. So is
`driverError`, which the presentation prototype's `waitIdle` returns for a
result it does not know. Everywhere else such a result is `deviceLost`, but
from `waitIdle` that value means that the device has drained. The creation of
an object other than a presenter lies outside this rule and gives
`driverError` too (RHI-D189).

### RHI-D151: One order of checks after a lease ends

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
its rule for a poisoned buffer corrected by RHI-D155 · **Revisit:** with
RHI-D130 or RHI-D145.

RHI-D145 meant a program in the middle of a frame when its lease ends to go on
without an error, and RHW2 said only that its commands are dropped. A debug
mode that checked before it dropped would report a draw in the program's open
pass as outside one, since the pass counts as closed; one that dropped first
would not. And a loss that another thread observes ends a lease the program has
every reason to think it holds, so its next present would be called a
programmer error for what it could not know, while RHQ8 lets every call be made
after a loss.

RHW2 now has one order: the thread, the loss, the use of an ended lease, and
then the drop, before any other check. An ended lease is thus reported only on
a live device, where the program ended it itself, and explicit uses of it are
still reported there.

A dropped command is not recorded. RHG7 gives a use to what a recorded command
names, so a dropped one uses nothing, and a texture that only such a command
names can be destroyed before the pool's reset. That settles RHC11's poisoned
buffer too, and RHG7 says it for both. A draw after a `beginRenderPass` that
ran out of reservation is there the same case as the draw above, so the debug
mode makes no check of what a poisoned buffer drops. What was recorded before
the failure or the lease's end keeps its uses.

### RHI-D152: Two more native calls a test may not ask for

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
its second program replaced by RHI-D157 · **Revisit:** with RHI-D146.

RHI-D146 read every oracle that compares native calls against its requirement
and missed two. Oracle 25 has a later barrier whose only destination is the
host and expected it to be emitted. RHB12 lets the host's part need nothing
native, Metal has no stage or visibility option for the host, and
[the prototype's lowering](../../research/rhi/experiments/p1-nga-port/src/nga/metal/state.d)
gives such a barrier no destination, so its encoder emits none. What RHI-D84
asks is the barrier's source, after widening and mapping, and that is now read
whether or not a call follows; a second program, whose later barrier also names
a device stage, has to make the call.

Oracle 30 allowed no scratch memory at any of its three pitches, where RHB19
forbids staging only above Metal's limit. At and below it the test now asks for
pitches the native copy takes and for equal bytes.

### RHI-D153: A lease that can be copied owns its pixels

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
widened to every swapchain by RHI-D156 · **Revisit when** a presenter needs
copies and clipping at once.

P1 reads back what it drew into a lease. Vulkan promises those pixels only for
a swapchain created with
[`clipped`](https://docs.vulkan.org/refpages/latest/refpages/source/VkSwapchainCreateInfoKHR.html)
off: with it on, a pixel under another window reads back as anything, and a
fragment shader need not run for it. A test alone cannot ask for that, and a
program that copies its frame would meet the same hole, so RHW2 has the
presenter create its swapchains unclipped when it was created to allow copies,
and leaves it the choice otherwise. `sparkles:vulkan-wsi` creates them clipped
today and has to offer the other. A Metal drawable's texture has no such rule.

### RHI-D154: Two readings at 9eb523bc0

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the controls named open here.

Astra and a Claude model classified at `9eb523bc0` every variant that RHI-D149
had named as unread, each before seeing the other's answers and neither blind,
since P1 prints its verdicts beside the inputs. They agree with each other and
with the page on all of them:

| Trace                        | Two agreeing readings                                                                                                                    | Added since, unread                                                                                                             |
| ---------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------- |
| P1, a lease's first use      | a copy as the first access, clean                                                                                                        | none                                                                                                                            |
| P1, a kept recording         | the saved failure at `end`, `deviceLost` after a loss, commands after the lease's end dropped and clean, a new recording after the reset | RHI-D151's three: a draw in a pass left open, a loss observed just before the present, a texture that only a dropped copy names |
| P1, recovery                 | the `timeout` while either proof is missing, and the recovery after a discard, which waits for the point alone                           | none                                                                                                                            |
| P1, results on a lost device | `deviceLost` from each of the three acquires, with no native call                                                                        | none                                                                                                                            |

What neither could derive was in the requirements, not in the verdicts:
RHI-D150 and RHI-D151 answer the two that changed what a program sees. The
inputs both asked to have stated, such as when the loss is marked and that no
earlier frame is left in the recovery after a discard, change no verdict and
need no new reading.

### RHI-D155: The command that poisons is still checked

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D151.

RHI-D151 took every dropped command of a poisoned buffer out of the debug
mode's checks, the one that poisoned it among them. A blit whose formats RHG11
does not pair is both: the programmer error that RHV4 lists and the failure
that poisons the recording, and it would have gone unreported. Only a command
that enters a recording already poisoned is now exempt, which is what a draw
after a failed `beginRenderPass` needs. None of them uses what it names.

The format check comes before the reservation, so a full pool does not turn
`invalidArgument` into `outOfMemory`. And since a command can fail inside a
pass whose end is then dropped, `end` makes no native call on a poisoned
recording, as on one whose lease has ended.

### RHI-D156: Every swapchain is unclipped

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a measurement shows what clipping would save.

RHI-D153 left clipping open for a presenter without copies, as if only a copy
could see the difference. A fragment shader can also write to memory, which
RHB1 enables and RHG9 to RHG14 allow with no exception for a covered window,
and Vulkan lets the whole invocation vanish for a clipped pixel. So every
swapchain the library creates has
[`clipped`](https://docs.vulkan.org/refpages/latest/refpages/source/VkSwapchainCreateInfoKHR.html)
off. A driver that never clips passes any test of the pixels, so P1 reads the
flag in the creation structure. `sparkles:vulkan-wsi` keeps the choice for its
other clients and takes the library's in both places it creates one.

### RHI-D157: A device destination forces no native call either

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D152.

RHI-D152 gave oracle 25 a second program meant to force a native call, by
naming a device stage in the later barrier. It had no work between its two
barriers, so the first, which orders everything before it against everything
after it, already covered the read, and RHB12 lets a backend leave out a
barrier that adds nothing. The second program is now held to the same check as
the first: the source the backend computes, and the native mask only where a
call is made. A copy between the barriers, whose result the last dispatch
reads, gives the later one a dependency the first cannot carry.

### RHI-D158: Two readings at e703b4e78

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a fixture of oracle 23 is rewritten in substance.

Astra and a Claude model classified at `e703b4e78` the three controls that
RHI-D154 had left unread, each before seeing the other's answers and neither
blind. They agree with each other and with the page: the draw in the closed
pass and the texture of the dropped copy are clean, and the present after an
observed loss returns `deviceLost` with no report and no native call. With
them every variant of oracle 23 has two agreeing readings.

Their notes made inputs definite, such as where the PSO is bound and that the
texture has no live view. RHI-D156 adds a check of P1's creation structures.
Neither changes a verdict, so neither needs a new reading.

### RHI-D159: A presenter waits in slices

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** [Q11](#q11-waiting-from-a-fiber) changes how the library
waits.

RHQ5 ends a wait in progress when another thread observes a loss. On Vulkan a
presenter's call waits on its own thread, in the native acquire, in a wait for
a semaphore or a fence, or for a lock. A device the driver has lost ends the
native ones; a loss only the library has marked, injected or from another
window's quarantine, does not, and P1 even required the full timeout as the
native argument, 584 years of it.

Two ways were open: to exempt these waits from RHQ5, or to cut them. They are
cut, since a window that hangs because another one failed is what the mark is
there to prevent. A slice of 250 ms costs a blocked acquire four extra calls a
second and bounds the delay a person would notice. The full remainder is still
converted and saturated as RHI-D99 says, and then cut, so the caps of the
native calls are still checked, though no argument reaches one; a finite slice
also keeps the acquire clear of Vulkan's rule against an infinite wait.

A public timeline wait is bound by RHQ5 already and keeps its own way. An image
that arrives in the slice in which the loss is marked is acquired natively but
never leased, and leaves with the presenter's native state.

### RHI-D160: A lost surface comes before a timeout

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D114.

An acquire on a lost surface that ran out of time at a point returned surface
lost in P1, and one that ran out at queue zero's lock `timeout` by RHW2's own
words. Both are true, and only one is of use: `timeout` invites the program to
try again with the leases it holds, while nothing is granted until it has let
them go. So the surface wins over every `timeout`, whichever wait used the
budget. RHI-D147's order stays above it: the thread, the loss of the device,
and then the surface. The cleanup is as outstanding as it was either way.

### RHI-D161: One check decides the handoff

**State:** accepted (author, under the owner's delegation of 2027-01-02); a
loss that ends the wait for a lock decides too (RHI-D163) ·
**Revisit:** with RHI-D122 or RHI-D123.

On Metal a loss reported while `present` runs met two rows of RHW9's table: a
presented drawable is released, and a loss observed later keeps it until the
drain. With a quarantine set before the call returns, RHQ15 forbade the release
outright. Apple's signal of a drawable does not present it, so the interval is
real, and the library has to say whose the drawable is in it.

The last reading of the loss mark decides, made once nothing else can stop the
call. If it finds no loss, the presenter presents and gives up its reference
once the call returns, whatever happens in between: the window system then
holds the drawable, and keeping it would only starve a window whose frame is
already out of the library's hands. If it finds a loss, nothing is presented
and the drawable stays with the presenter. RHQ15 names the exception beside
the one it has for a teardown already begun, and words it for a drawable that
a discard, or a later call that observed its point, had already decided to
release: a mark set during that release met the same two rules.

The same question has the same answer on Vulkan, where the table gave the
result of a native present and "device lost" alike to a loss marked while that
call was blocked. Only the reported outcome differed there, since the native
state waits for the drain in both. The rule therefore stands in RHW9's common
part.

### RHI-D162: The program makes the borrow ready

**State:** accepted (author, under the owner's delegation of 2027-01-02); a destruction without a
borrow on a live device marks it lost and parks, and quarantines nothing (RHI-D169) ·
**Revisit when** a window system can lend its connection without waiting or
running callbacks.

RHW6 had each call hold the display's borrow only while it calls into the
window system, so the presenter took it itself, once for each slice. On Wayland
taking it is no small thing. `beginNativeIo` ends the event loop's pending read
of the display by `cancelAndWait`, which drives the loop with no deadline until
the cancellation is reported, runs whatever other callbacks are ready, and can
fail; `endNativeIo` starts the read again and can fail too. So an acquire with
a timeout of zero could wait, a callback of the program's could run inside a
presenter's call, where RHW6 counts on none but the diagnostic one, and an
error after a successful acquire could lose the image.

Two ways were open: a bounded way to borrow that runs no callback, which the
event loop does not have, or to do the work outside the call. The program does
it, once for a frame if it likes. Its errors and callbacks are then its own,
and RHW2's budget, RHW6's one call at a time and the results already returned
hold as they stood.

A call that needs the borrow and has none does nothing, but for two. A present
submits first, as it did when borrowing failed: the frame's work is done and
only the showing is lost. A destruction cannot fail. Refusing it would hold the
device and the window for a connection that may be dead; going on without the
borrow can block for ever in the driver, on the read the loop still holds; and
preparing it inside would bring back the wait and the callbacks. So it keeps
what it cannot release. Parking has a later release on a lost device. A live
one has none, and the existing rule for a cleanup that cannot be discharged,
quarantine, is the only safe end. (RHI-D169 supersedes this: the destruction
marks the device lost first and parks.) A program avoids it by making the
borrow
ready first, and learns of a failure there before it destroys anything.

On Metal nothing changes: there is nothing to make ready, and the row for a
present given no borrow stays.

### RHI-D163: A loss at a present's lock decides it

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit:** with RHI-D161.

RHI-D161 lets the last reading of the loss mark decide, made once the locks are
held, and RHI-D159 ends a wait for a lock when a loss is marked. A present whose
submission is accepted and which then waits for the present queue's lock, held
by another window's blocked FIFO present, met both: it had to leave without the
lock and so without the reading that decides. Without the lock one could say
"not attempted", with the mark "device lost".

The reading that ends the wait is a reading of the same mark for the same
question, so it decides in the same way: the point is returned and the
presentation is device lost. "Not attempted" keeps two causes the program can
tell apart from a loss, a borrow it did not make ready and a rejected
submission. The other window's own call, whose present is under way, returns
what that present returns.

A loss can also follow a present that failed to enqueue, before the presenter's
consuming submission is made. The table then named two obligations, and the
last row's holds: a lost device gets no new submission. On Metal a present
waits for no lock between its acceptance and its last reading, so nothing
changes there.

### RHI-D164: A presenter's lock always has a deadline

**State:** accepted (author, under the owner's delegation of 2027-01-02); the clock's
range ends a tick earlier (RHI-D168) ·
**Revisit when** `sparkles.base.sync`'s deadline form saturates on its own, or
its lock can be interrupted.

RHI-D93 takes the lock's form without a deadline when the timeout passes the
clock's range, and RHI-D159 gives a Vulkan presenter's wait for a lock a
deadline at the end of each slice. RHG3 named both conditions in one sentence,
so an acquire with `Duration.max` could still wait without a deadline, which
nothing but the lock's holder can end, and miss a loss for as long as the lock
was held.

For a Vulkan presenter the slice replaces the timeout in that comparison. It is
250 ms at most, so the clock has room for it but at the very end of its range,
where the slice is shortened, and at the last reading the lock is tried without
blocking. Every attempt's deadline is recorded, one that ran out included,
since the 50 ms for which P1 holds the lock cannot tell a deadline from none.
Metal's presenter and every other user of a lock keep RHI-D93's rule: no slice
cuts their waits, and RHQ5 ends Metal's wait for an answer by waking it.

### RHI-D165: Time is judged over processes

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a benchmark can choose its physical pages.

RAL16 took the median of 7 replays in one process. Those replays share the
process's physical pages, so their median cannot remove what the pages do to
the time. Thirty processes, one after another on a quiet machine (a Ryzen 9
7940HX at a load of about 2), gave these ratios to the C++ allocator's net time:

| Trace    | Median | Range        | Processes at or below 1.0 |
| -------- | ------ | ------------ | ------------------------- |
| textures | 0.91   | 0.87 to 1.00 | 30 of 30                  |
| roots    | 0.96   | 0.90 to 1.09 | 22 of 30                  |
| slots    | 0.74   | 0.70 to 0.97 | 30 of 30                  |
| mixed    | 0.94   | 0.90 to 0.97 | 30 of 30                  |

One process therefore fails a bound that holds, 8 times in 30. The time is now
the median over at least 15 fresh processes, never run side by side, which would
disturb each other. The limits stay, and so does the instruction bound in every
process, since instructions do not depend on the pages.

This changes what is accepted, in both directions. Eight processes at 0.99 and
seven at 1.09 now pass, where each of the seven alone failed before. One
process at 0.951 times the instructions fails the trace though every other is
at 0.90, where a single run might have been one of the others.

### RHI-D166: The readings R1's implementation needed

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the review of R1's code finds one of them wrong.

Whoever built `sparkles:range-alloc` listed the places where RAL1 to RAL18
could be read in two ways, and built one. Each of these readings now has a
clause:

| Requirement  | The reading                                                                                                                                              |
| ------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------- |
| RAL2, RAL10  | with a clock there is no free without a point; without one, the retiring allocator is its parent, which forwards nothing                                 |
| RAL4         | a constructor halts when its host allocator refuses, as it can return no failure                                                                         |
| RAL6         | a list's `available` counts its live spaces alone, though its `space` covers all offsets                                                                 |
| RAL7         | a bump range's `expand` by no units fails too on an extent that is not the last                                                                          |
| RAL10        | an outstanding extent counts at every marked parent, so each refuses its reset; a free the parent refuses at once returns `false`, and counts as dropped |
| RAL11        | the abandon hook is `void abandon(Handle)`                                                                                                               |
| RAL12        | `goodAllocSize` of a list is the least of its live spaces'                                                                                               |
| RAL14, RAL17 | a segregator's free has to agree by size and by space; a collector counts lengths                                                                        |
| RAL15        | a heap of 32-bit entries may limit granules and live extents together to below 2^31 − 1                                                                  |
| RAL18        | an allocator that carries the busy mark checks it on direct calls too                                                                                    |

Two rows change what a conforming allocator is. RAL15's lets a heap refuse a
configuration the text had allowed: `2^31 − 2` granules with one extent pass
the prototype's separate checks of each number, and their sum is the first the
limit excludes. No requirement had promised every size a constructor can be
given, but none had named a refusal either. RAL4's makes a halt of what was
unsaid, when the host allocator refuses a constructor; a leaf or a queue that
cannot grow later stays an ordinary failure.

The list's row came from a review of the code, not from that list. The answer
used to be the first live space's. With a first space of granule 64 and a second
of granule 1, retiring one extent of the second marked its live neighbour's
units as retired, whose own free was then refused. A collector that counted
rounded units could likewise count one size in and another out.

### RHI-D167: Two readings at bf2e828bd

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `bf2e828bd` the six groups of P1's
variants that RHI-D159 to RHI-D161 had rewritten or added, each before seeing
the other's answers and neither blind. They agree with each other and with the
page on all six: the recorded arguments of the longest and the 584-year
timeouts, a loss or a quarantine between two slices, an image acquired as the
loss is marked, an image that comes after several slices, a lost surface whose
cleanup runs out of time at the lock, and a loss on each side of the last
reading. Both read the waits for a lock as having a deadline, which RHI-D164 now
says.

RHI-D162 to RHI-D164 add variants that nobody has read: the borrow's leg, with
its failures and its destructions; a loss and a quarantine while a present waits
for the reserved queue's held lock; a present that fails to enqueue while the
loss is marked; and the recorded deadlines of a lock, at the end of the clock's
range too. What a present does with no borrow, which P1 and F1 had as a failed
borrow, keeps its verdict.

### RHI-D168: The clock ends at the last finite deadline

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** `sparkles.base.sync` represents "no deadline" outside the
clock's range.

RHI-D164 shortened a slice to the end of the clock's range, and that end is the
one reading a lock does not take as a deadline: `Deadline` keeps tick `long.max`
for "never", so `lockUntil` with `MonoTime.max` waits like `lock`. The
twenty-sixth round's `deadline.d` showed it for a reading 100 ms before the end,
where the presenter would again have waited for the lock's holder and nothing
else. The range therefore ends a tick earlier, and a reading there or past it
takes the attempt that does not block. For every other user the change is
invisible: a timeout that ends at `MonoTime.max` waited without a deadline
before and does now.

### RHI-D169: A destruction without a borrow parks

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program needs the device to outlive such a destruction.

RHI-D162 had a destruction given no ready borrow on a live device quarantine it,
and left open what came first. RHW9 told it to discard its leases as a discard
does, which waits for queue zero's lock and submits, and on a live device whose
lock a blocked present holds such a wait has nothing to end it. The mark comes
first now, so there is nothing to wait for and nobody else gets work in between.

Quarantine was more than the case asks. The device is lost to the program either
way, but a device that is only lost can still be drained: its retirements
complete, its other windows are reattached, and this window comes free once its
connection lends again. That is what RHW7 gives a presenter destroyed just after
a loss, so the destruction takes the same path and adds no state of its own.
Keeping the device live would need someone to observe and release the presenter's
work after the presenter is gone.

The price is a connection that never lends again. Before the drain the program
can quarantine, which retains the state at once; after it RHQ15 forbids that,
and what is parked stays for the life of the process, with the window, the
connection and the device. A program that knows its connection is dead therefore
quarantines instead of draining. A cleanup step that fails four times on a live
device still quarantines (RHW9): there the driver, not a missing borrow, stands
in the way.

On Metal the rule is the same: the destruction marks the device lost, joins the
acquisition thread and parks the layer and the drawables.

### RHI-D170: The drain waits for what no queue waited for

**State:** accepted (author, under the owner's delegation of 2027-01-02);
the steps and their results are RHI-D173's and RHI-D174's ·
**Revisit when** Vulkan lets a wait for the device cover an acquisition, or
proves one by a fence given to the acquire.

`vkAcquireNextImageKHR` may return while the window system still reads the
image, and signals its semaphore later. That signal belongs to no queue.
`vkDeviceWaitIdle` waits for the queues alone, and the window-system group of
Khronos agreed that it is not meant to cover the signal
([Vulkan-Docs 1059](https://github.com/KhronosGroup/Vulkan-Docs/issues/1059)).
An image acquired as the loss was marked, or leased and then lost before its
first submission, leaves such a signal behind. With a loss only the library has
marked, the driver is healthy, its wait succeeds, and the presenter would
destroy a semaphore with a signal still to come.

On a live device every acquisition is consumed: by the frame's submission, or by
the presenter's own, which a discard and a destruction make and retry (RHW9), so
each teardown there has its proof. A lost device admits nothing more, and that
is where the gap is. The remedy named in that discussion is to submit a wait,
which turns the signal into work of a queue. `waitIdle` does it, since it
alone runs
with every other call finished. It is private and signals nothing of the
program's, so the program sees admission closed as before. It needs no memory
of its own: on a lost device the record for that image's consuming submission
has no other use.

The discussion names a second remedy, a fence given to the acquire. The
presenter gives the acquire a semaphore alone and has a queue wait for it, so
one mechanism serves the frame, a discard and the drain.

Where the driver answers a batch with neither success, a memory failure nor a
loss, nobody knows whether the semaphore is waited for, and a second wait could
be one too many. Quarantine is then the honest end, here and for a frame whose
submission ended so. The cost of the rule is a wait as long as the window
system's, which every consuming submission had already, and Metal's drain for a
drawable (RHB17).

### RHI-D171: What round 26's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D162 and RHI-D164.

Two readers of `62facbc59` derived the same verdicts and named the same points
that they had to assume. Each has its words now:

- A present waits for the reserved queue's lock only after its own submission is
  accepted and queue zero's lock released (RHW6). The other order would delay
  its own submission by the block the reserved queue is there to avoid.
- RHW6's checks come before a call's own, so a reattachment and
  `releaseParkedPresenters` without a ready borrow are `invalidArgument` before
  the drain too.
- A cleanup step that may touch the connection waits for a call with a ready
  borrow. Vulkan does not say that returning an image reads the display, nor
  that it does not, and a later call costs nothing but an image for a while.
- Taking the connection back ends the borrow even when it fails, and a borrow is
  ready for its own connection and its own loan alone.
- A slice is 250 ms, or what is left if that is less, so that every
  implementation records the same requests.
- "Not attempted" for want of a borrow is said of an accepted submission. A
  rejected one is not attempted whatever the borrow, and an uncertain one is
  device lost.

### RHI-D172: Two readings at 62facbc59

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `62facbc59` the variants of P1 that
RHI-D167 had left unread, each before seeing the other's answers and neither
blind. They agree on all four groups: the borrow's leg, a loss and a quarantine
while a present waits for the reserved queue's lock, a present that fails to
enqueue while the loss is marked, and the recorded deadlines. Three of the
verdicts they agreed on have changed since. A destruction without a borrow on a
live device parks and no longer retains (RHI-D169), the end of the clock's range
is a tick earlier (RHI-D168), and both asked for the lock order the page
assumed (RHI-D171).

Nobody has read the variants as they now stand: that destruction with queue
zero's lock held, over a lease and over a rejected consumer; the last finite
deadline and the two last readings; the drain's leg; an image's return that
waits for a ready borrow; a borrow that ended or belongs elsewhere; the calls
without a borrow before the drain and under quarantine; and F1's fence reset
without a borrow.

### RHI-D173: An unknown wait stays unknown

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** Vulkan says what an unmapped result of a submission leaves of
its waits.

RHI-D170 quarantined a device whose frame had an unmapped result if the native
wait succeeded, and took a native loss for the drain. The loss proves no more
than the success. Vulkan gives a command that returns a device loss the in-use
effect it would have had if it had succeeded, and a wait that succeeds covers
what the queues were given. Whether the frame's wait ever reached a queue is
what nobody knows, and no later command makes it appear. So either result of the
native wait ends in quarantine.

The same rule gives a submission that itself reports the loss a better standing:
it counts as made, and the native wait after it covers it. `waitIdle` therefore
goes on to the next acquisition after such an answer. Stopping there would leave
the others outside the proof. A second reader proposed to stop at the first
batch not accepted; that holds for a memory refusal and a quarantine alone.

A failure to reset the present fence is no such case. The library knows that it
made no submission, whatever the program was told, and the acquisition gets its
batch.

### RHI-D174: The drain's steps decide `waitIdle`'s result

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D170.

Four requirements had a `waitIdle` return `deviceLost` when a counter
contradicted its native wait, which on a device that is not quarantined
announces a drain. RHW7 had the same call submit batches and wait again, and
either can fail. A counter's verdict is now a loss mark and a failed
observation, no more, and the result comes from the last step taken. A batch
accepted in a call that failed later is not made again by the next.

Where a presenter has nothing uncovered, the first native wait already covers
all there is, and a second would add only a way to fail. A device with no
presenter keeps its single wait, so nothing changes for it.

### RHI-D175: A parked release names its connection

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a window system without a borrow turns out to need one.

`releaseParkedPresenters` releases what one connection's windows left, and was
given that connection only as a borrow, where the window system requires one.
RHW6 never said which do. `sparkles:wsi` has the answer: its specification asks
for the pair of calls around a native use of Wayland's display alone, and no
other backend has such a pair. Its X11 backend opens a connection for each
call, so a thread can own two, and nothing then told the two apart.

| Window system | A borrow is required                                                                  | What the connection is                         |
| ------------- | ------------------------------------------------------------------------------------- | ---------------------------------------------- |
| Wayland       | yes: the event loop's pending read has to end before a driver reads the display       | the display                                    |
| AppKit        | yes, with nothing to prepare: it shows that the main thread lends the layer           | the main thread, the only one                  |
| X11           | no: `sparkles:wsi` keeps no read of it pending, and XCB lets several readers share it | the connection, of which a thread may own many |
| Win32         | no: a window belongs to its thread, and nothing is lent                               | the owner thread; the process has one instance |
| Android       | no: the surface belongs to the activity, and one owner thread serves the process      | the owner thread                               |

Two forms were open. A separate connection argument, for the systems without a
borrow, gives the call two signatures or an argument that repeats the other. The
other keeps the two arguments and has the second always name the connection: a
ready borrow already does, and elsewhere a token does, with nothing to make
ready. It is the smaller change, and the one taken. The token is asked for by
this call alone. Had every X11 call to take one, a live destruction that omits
it would lose the device, for a lack of preparation that X11 does not have.

An empty connection succeeds because a program that ends a connection cannot
be expected to know whether anything of it was parked.

### RHI-D176: What round 27's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02); which
calls do the older cleanup, and what an acquire's refused cleanup returns, are
RHI-D180's and RHI-D181's ·
**Revisit with** RHI-D171.

Two readers of `c11bb0687` agreed on every verdict of oracle 23 they derived,
and again named what they had to assume. Each has its words now:

- A present consumes its own frame's render-finished semaphore in the same
  call, as a discard does its acquisition's. Left to a later call, the semaphore
  would have nothing to observe there. Both also do the older cleanup that needs
  no wait, so that a program that only presents does not pile it up.
- An acquire whose cleanup is refused for memory returns `outOfMemory` and
  requests no image. Going on would take another image while the presenter
  cannot give one back.
- The present fence is reset in every present that gets that far. Vulkan allows
  the reset of an unsignalled fence that nothing uses, and a skipped call would
  make the failures of RHI-D110 depend on what came before.
- A destruction without a borrow reads the device's state where it parks, and a
  detached presenter has nothing to park and no device to mark.
- A timeout of zero asks for no wait, so the clock's range does not concern it.

### RHI-D177: Three rules the allocators cannot meet as written

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D166.

The code of `sparkles:range-alloc` showed three places where the text asked for
what no allocator of this design can do. None changes a limit that is measured:

- RAL6 took a list's gaps out of `available` and forgot the other combinators
  that span spaces. A segregator, a fallback allocator and a frame ring report
  the smallest extent around their parents or arenas as their `space`, and the
  sum of what these have free as `available`.
- RAL15 lets the tagless heap refuse a configuration its 32-bit entries cannot
  hold. The offset heap has such entries too, with limits of its own: its node
  numbers and granules are 32-bit, and it keeps two nodes for an extent.
- RAL18 has an allocator check its busy mark on every direct query. RAL2 lets
  `alignment` be an `enum`, which runs no code. The members that return a mark
  cannot check it either: a combinator reads the mark through them while it is
  set.

### RHI-D178: Two readings at c11bb0687

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `c11bb0687` the seven groups of P1 and F1
that RHI-D172 had left unread, and agree with each other and the page on all of
them. Agreement on a verdict is not its proof. Both gave the drain that the page
then printed for a submission with an unmapped result followed by a native loss,
and astra found it unsafe: RHI-D173 changed it.

Nobody has read the variants as they now stand: an unknown wait under either
result of the native wait; a batch or a submission that itself reports the loss;
each way `waitIdle` first learns of a loss, with a failure at each later step;
the two X11 connections; a destruction over each kind of rejected consuming
submission; a cleanup refused for memory at an acquire; the detached presenter
without a borrow; and F1's reset of a fence already unsignalled.

### RHI-D179: An image is never returned twice

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** Vulkan says what an unmapped result of an image's return leaves
of the image.

RHW9 had a failed step of cleanup made again. For a consuming submission refused
for memory that is right, since Vulkan leaves its semaphore as it was. An image's
return has no such failure: `vkReleaseSwapchainImagesKHR` lists a lost surface,
which retires the generation, and the two results every call may have. After one
of those nobody knows whether the image went back, and returning an image the
presenter no longer holds is an error of its own.

So the loss rule every other native call has holds for the steps of cleanup too.
The acquisitions behind them were waited for already, so they need no batch and
quarantine nothing in the drain. A destruction keeps RHI-D31: a step it cannot
discharge on a live device quarantines the device.

### RHI-D180: What a present and a discard owe the older work

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D176.

RHI-D176 gave one sentence two duties: to make the call's own consuming
submission, and to take on what older calls left. Its subject was a discard and
a present that leaves its render-finished semaphore behind, so a present that
was enqueued, the ordinary one, owed the older work nothing, though P1 counted
on it. The duties are apart now. Older work follows the call's own, when its
outcomes stand and a loss can no longer change them. A rejected present stays
out of it: it submitted nothing, and the program will call again with the same
lease.

A discard had no result of its own on a live device. It hands the lease back,
and that always succeeds, so a refusal for memory, which the presenter makes
good later, is no failure of the program's call and goes to the callback alone.
A loss is different: every later call returns it, and the program starts its
recovery sooner if the discard says so.

After a refusal for memory the rest of the cleanup waits for the next call. The
driver has just said that it has none to give.

### RHI-D181: The first refusal ends an acquire's cleanup

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D160.

RHI-D176 had an acquire return `outOfMemory` when a step of its cleanup is
refused for memory, and left open whether the other steps are still tried. That
shows: after a destruction that parks, the drain submits a batch for each
acquisition still waiting. Stopping at once is the one rule that needs no list
of what may follow, and the next acquire goes on from there.

RHW5 gave its own answers to the same acquire, surface lost and the recovery's
`timeout`. A lost surface stays first, for RHI-D160's reason: nothing is granted
until the program lets its leases go, however much memory there is. `outOfMemory`
comes before `timeout`, since it says why the call gave up, and a program that
frees memory can do something about it.

### RHI-D182: What round 28's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D176.

- A native wait of `waitIdle` that fails for memory or with an unmapped result
  leaves the loss mark as it was (RHQ6). It gave the queues nothing, and the
  program learns from `driverError` that it has no proof. The prototype's
  backend and R2's do so.
- The present fence is reset after the submission's last reservation and before
  its native call (RHW9). A reservation that fails then rejects the submission
  on a live device, and no reset can have lost it first.

### RHI-D183: Two readings at 5dce6cf94

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `5dce6cf94` the eight groups of P1 and F1
that RHI-D178 had left unread, and agree with each other and the page on the
outcomes it prints. One of them the page printed without a requirement behind
it, an older consuming submission made again by any next present: both readers
noted the gap, and RHI-D180 closed it.

Nobody has read the variants as they now stand: an image's return with an
unmapped result; the older work of an enqueued and of a rejected present; a
discard's two results; one refusal with two consuming submissions left; that
refusal against a lost surface and against the recovery's `timeout`; and, in F1,
a reservation that fails before the reset and a `waitIdle` that fails on a live
device.

### RHI-D184: One order for the steps of a cleanup

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D181.

RHI-D181 stops an acquire's cleanup at the first refusal, and no page said
which step comes first. With one consuming submission to make again and another
lease's image to return, a driver that refuses the first for memory and answers
the second with `VK_ERROR_UNKNOWN` left a live device and `outOfMemory` in one
implementation and a lost device in the other.

The steps now go in phases: submissions, points, returns, retirement. A
submission comes first because nothing else can follow for its lease until it
is made, and because a refusal there is the mildest failure a cleanup can meet,
so the presenter meets it before it does what can lose the device. Within a
phase the oldest acquisition is first. Presents, discards, destructions and the
drain's batches keep the same order, so one record of native calls is right for
each.

Two more results follow from the order. The extent is judged after the cleanup,
so a refused step comes before the extent's `invalidArgument`: the
cleanup is owed whatever the program asks for. And once a surface is known to
be lost, its other images are not returned, since the destruction of its
swapchains takes them and a second answer would say nothing new.

### RHI-D185: A busy window costs no device

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a driver is seen to refuse a presenter with a result the table
loses a device for, such as `VK_ERROR_INITIALIZATION_FAILED`.

RHQ14 maps the native results of a submission, RHW2 those of an acquire and
RHW9 those of a cleanup. Nothing mapped those met while a presenter is made, so
a failure there could mark the device lost or not, and end another window's
leases or not. RHW1 now has one table for a creation, a rebuild and a
reattachment.

Every result without a row of its own marks the device lost, as elsewhere. One
gets a row: `VK_ERROR_NATIVE_WINDOW_IN_USE_KHR`. Vulkan defines it, it says
exactly what is wrong, and it leaves nothing uncertain, so the other windows of
the device go on. A creation and a reattachment give `invalidArgument`, as RHW1
does for a second presenter of the library's own, which it refuses before any
native call; the program passed a window it may not use.

In a rebuild the program passed nothing wrong: the window was its presenter's
and another swapchain has taken it since. `invalidArgument` there would read as
a bad extent, `unsupported` as a missing predicate, and `outOfMemory` as a
shortage. What the presenter has to do is what it does for a lost surface: let
every lease of the surface end, release the swapchains and the surface, and
create both again. So it returns surface lost, and a program needs no case of
its own.

### RHI-D186: A new surface is checked like the first

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
its rule for the format made exact by RHI-D194 · **Revisit with** RHW8's modes
or RHI-D114.

After a lost surface the presenter makes another, and that one **may** offer
less: Vulkan promises FIFO and colour attachments of every surface, and neither
mailbox nor a copy source. Asking such a surface for the mode's image count
breaks Vulkan's rules, RHW8 forbids another mode, and RHW2 had no result for
it. The acquire returns `unsupported`, as the creation would have, and says
which predicate failed.

The bare surface is released, not kept: the next acquire then has one way to
begin, and a window that moves to an output with the capability gets a surface
that knows it. A rebuild on the surface the presenter already has makes the
same check, since a surface's answers **may** change while it lives; it has no
surface of its own to release, and the old swapchain stays.

The surface's formats are checked too, and the format of the leases before is
kept where it is still offered, so that a program's PSOs go on fitting. Where
it is not, the lease names another, as it names its extent.

### RHI-D187: What the presenter's table of states left open

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program has a use for reattaching a presenter of a live
device.

Every state of a presenter was set against every public call. Five cells had no
answer, or one that was not true:

- A present or a discard given a lease that has ended, twice discarded for
  instance, or another presenter's. The lease's serial tells, so every build
  refuses it with `invalidArgument`, and the debug mode reports it. Left
  undefined, it could consume an acquisition twice.
- A reattachment of a presenter whose device is live. Nothing has to be rebuilt,
  and the release before the creation would skip every cleanup a destruction
  owes, so it is `invalidArgument`.
- A reattachment to a device already lost. It is `deviceLost` before the old
  state is released, not after, so the presenter does not end detached for
  nothing.
- `releaseParkedPresenters` of a live device gave `deviceLost`, which is false.
  Nothing is parked there, and it is `none`, as after a drain.
- A surface that reports an extent of its own without area, while the program
  still passes the window's last size. `paused` promises that no native call was
  made, which is no longer so, and no swapchain can be made of it: it is the
  `invalidArgument` of any extent the window system does not take, until the
  program passes the size without area and gets `paused`.

### RHI-D188: What round 29's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D180.

- A rejected submission's presentation is not attempted even where another
  thread observes a loss meanwhile (RHW9, RHI-D171).
- A discard's result is decided by its own consuming submission. A loss found
  while it does older work leaves `none`, and the next call returns
  `deviceLost`.
- It is a cleanup step's refusal for memory that ends a call's cleanup. The
  native present's own refusal is an outcome, and the cleanup follows it.
- RHQ14's rule for an unmapped native result excepts `waitIdle`'s native wait,
  as RHQ6 had it.

### RHI-D189: What the Vulkan backend's code asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D150.

Writing R2's devices, memory and queues meant choosing a reading in ten places,
and the review of that code found all ten right. The page now says them, but for
one it said already:

- the lock over the device's own lists follows RHG3 like the others;
- RHB1 names five optional features and the capability that reports each.
  Anisotropic samplers and the clamp of a depth bias get a capability of their
  own, since nothing else in the record tells;
- what `drawMesh` counts (RHC6), that an empty heap carries its error (RHM1), and
  that unequal ranges poison a copy (RHC7);
- a pool past its reservation hands out a buffer that stands for the failure,
  and **may** hand out the same one again (RHC11, corrected by RHI-D195);
- a device with fewer queues than asked opens (RHQ1), since a program works on
  one queue and reads the record for more;
- which programmer errors every build refuses (RHG1): a submission's arguments
  and a command buffer's state, both cheap to tell. A dangling handle is not;
- what a collection's failed query leaves queued (RHQ10).

One value was missing. RHI-D150 calls a native result nobody mapped
`deviceLost` everywhere but in `waitIdle`, and the backend gives `driverError`
where the creation of a heap, a timeline or a pool meets one. It is right to.
RHI-D150 loses the device where the library can no longer tell what the GPU
was given, what it has done or what a slot or an image now holds. A creation
that fails has given the GPU nothing and made nothing, so that reason ends
there, and a device that refused one object goes on serving the rest. A
presenter's creation stays outside (RHI-D185): it acts on a window and
on swapchains that others share.

### RHI-D190: Two readings at 583837959

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `583837959` the groups of P1 and F1 that
RHI-D183 had left unread, and agree with each other and the page on every
verdict it prints. Astra wrote its predictions down before it saw the other
reading; the Claude model read the page's verdicts first. F1 has both its
readings now. Both found that the order of a cleanup's steps could change a
result P1 did not print, which RHI-D184 settles.

Nobody has read what RHI-D184 to RHI-D187 add to P1: a refused submission
beside an image's return that loses the device or the surface; each class of
failure while a presenter is made or reattached; a rebuild refused by a
predicate, a busy window, a failed query or the reading of its images; an
ended or a foreign lease presented or discarded; and a reattachment and a
parked release on a live device.

### RHI-D191: One format and one image count

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program asks for an sRGB, a wide-gamut or a floating-point
window, or for more leases at once.

- _Format._ A surface lists formats in an order of its driver's own, so the
  first usable one differed between drivers, and no page said which to take.
  RHW1 now has a list. The plain formats come first because the painters blend
  encoded colours, and an sRGB target blends linear ones (RHG12);
  `sparkles:vulkan-wsi` prefers them too. `bgra8Unorm` leads as the one Metal's
  layer takes as well. Only the sRGB non-linear colour space counts, since the
  lease names a format and no colour space. On Metal the page allowed an sRGB
  layer and nothing could ask for it; it is `bgra8Unorm`, as in P9.
- _Image count._ An acquire's bound is the count less the mode's minimum, so
  the count asked for decides how many leases a program can hold. One more than
  the minimum lets it hold one and acquire another, which is what a frame in
  flight takes, and `sparkles:vulkan-wsi` asks for the same. Two
  implementations over one driver then have one bound. A driver **may** still
  make more, and a surface's maximum **may** allow no extra image; an acquire
  past the bound says so by `timeout`.
- _Pacing._ A lost surface or a missing predicate is answered at once, so a loop
  around the acquire would spin. The program knows when its window changes and
  the library does not, so the program waits (RHW5).

### RHI-D192: An attempt releases what nobody used

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D185 or RHQ15.

Another thread **may** mark a loss, or quarantine the device, between any two
steps of a presenter's call. While a presenter is made this met two rules: RHW1
releases what a failed creation made at once, and RHQ15 releases nothing of a
quarantined device. Retaining would strand a window of whose presenter the
program has no handle. A swapchain nobody acquired from and no submission
named is unused on any device, so releasing it is safe, and it is a third
exception of RHQ15. A rebuild does the same: its old swapchains stay with the
device, its new one goes.

Every presenter's call was then set against a loss, a quarantine and the drain
between its steps. The drain never falls there, since `waitIdle` has the device
to itself, which now covers both devices of a reattachment. Four answers were
missing:

- A creation during which another thread marks the loss, while its own calls
  succeed. One reading at its end decides, as the last one before a native
  present decides that.
- A cleanup between two steps. It reads the mark before each, so a lost device
  gets no submission but the drain's.
- A destruction whose step fails while another thread marks the loss. It parks;
  only a failure on a live device quarantines.
- The destruction of a live device whose own wait fails. Nothing proves it idle,
  so it is quarantined.

### RHI-D193: A presenter is made at a size

**State:** accepted (author, under the owner's delegation of 2027-01-02) · the
extent it judges made exact by RHI-D198 · **Revisit when** a program needs a
presenter for a window it has not shown.

RHW1 and RHW9 had a creation make the swapchain, and only an acquire took a
size. On a surface that reports none, as Wayland's, the first swapchain had no
extent to ask for, and on a minimized window no legal one. Two readings were
possible: refuse, or make the presenter without a swapchain and wait for an
acquire, as the presentation prototype does.

A creation takes the size and refuses one it cannot use. Making the swapchain
later would move every failure of RHW1's table, and the reservation, to the
first acquire, and give a presenter one more state. The price is small: a
program knows when its window has no area, and has nothing to draw then. An
acquire's `paused` stays, since there the presenter exists already.

`invalidArgument` is shared with real mistakes, but a program can tell them
apart: it passed a size without area and knew, or the window shrank between its
last event and the call, which the callback says and the debug mode, which
reports only mistakes, does not.

### RHI-D194: A rebuild keeps the format last leased

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D191.

RHI-D186 had a rebuild keep "the format of the leases before", which says
nothing of a generation that granted none, and left open whether a reattachment
is a rebuild. What counts is what the program has seen: it made its PSOs for
the format of its last lease, so a rebuild goes back to that one even past a
generation in another. After a reattachment the program makes its PSOs anew on
another device, so the choice starts again from RHW1's list.

### RHI-D195: An overflow buffer is not a recording

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
corrects RHI-D189 · **Revisit with** RHC11.

RHI-D189 let several `beginCommands` past a pool's reservation return one
poisoned buffer, and in the same commit had every build refuse a second `end`.
With one buffer behind two begins, a correct program ends it twice, and nothing
in the calls tells that from a mistake.

The buffer is now a value of its own kind: a failure with the shape of a command
buffer. It was never begun, so it cannot be ended too often, recorded into too
late or submitted twice, and RHG1's checks and the debug mode's pass it by. Its
pool is known, so naming it on another queue stays an error. A wrong argument of
the `submit` comes before its `outOfMemory`, as before any poisoned buffer's
error: the program has to mend the call before a larger pool can help.

A real buffer that was poisoned keeps its real state. It was begun once and is
ended once, whatever failed in between.

### RHI-D196: What round 30's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D187 or RHI-D189.

- The loss that suppresses a report is that of the device the call is made on
  (RHW2). A lease of the lost device, given to its presenter after a
  reattachment, is an ended lease on a live one.
- A lost surface that a cleanup step finds goes to the callback, though
  retiring the generation discharges the step (RHW9): the message is how a
  present's caller learns of it.
- A wait for a point that runs out leaves its step due and the cleanup goes on
  (RHW9). Where the program's own leases alone reach the bound, the cleanup
  waits for nothing, so that the refusal is at once (RHW2), and where a surface
  is lost the cleanup runs before the answer (RHW5).
- Of several predicates that fail, the callback hears one (RHW1, RHW5).
- A surface's maximum of zero images means none (RHW2), and a device without
  host query resets has no timestamp class (RHC9).

Reading the sentences since RHI-D184 against each other found three pairs more.
A command recorded after the `end` of a buffer whose lease has ended had a report
from RHG1 and none from RHW2; it has none. A PSO refused with `unsupported` has
no way to say so but a null handle; RHG1 now says how such a value is given. And
RHG1 refuses four uses of a command buffer in a `submit` that RHV4 did not list.
A fourth, the reservation before "any native creation" against an extent judged
on a new surface before anything is reserved, was settled with RHI-D192.

### RHI-D197: Two readings at c2e7b7e13

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `c2e7b7e13` the variants of P1 that
RHI-D190 had left unread and those RHI-D191 added, and agree with each other
and the page on every verdict it prints. Astra wrote its predictions down
before it saw the other reading. Both found the same two gaps beside the
printed cases, the release under quarantine and the format of a reattachment,
which RHI-D192 and RHI-D194 settle.

Nobody has read what RHI-D192 to RHI-D194 and RHI-D196 add to P1, which the plan
lists with round 31.

### RHI-D198: One extent is judged

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
makes RHI-D193 exact; when the extent is read is RHI-D205's · **Revisit with**
RHI-D193.

RHW3 refused "the surface's own or the one passed", so a size of zero passed for
a surface that by then had a usable extent of its own could be read both ways.
The size passed is what the program last heard and the surface's extent is what
the images get, so only the latter is judged where there is one. A zero passed
then makes a presenter, whose acquires are `paused` until the program passes an
area, as they are for any presenter. The callback names the extent in every
refusal, since the program cannot otherwise tell which of the two it was.

### RHI-D199: A rebuild is retried while it is needed

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D139.

RHW5 had the next acquire try a failed rebuild again, while P1 had it grant from
the old swapchain once the window was back at the old extent. Both follow from
one question, whether the swapchain at hand can serve the acquire: a rebuild for
a size nobody asks for any more would replace a good swapchain, or fail again
for memory in its place. An out-of-date swapchain, a lost surface and a
predecessor that a creation has named can serve nobody, so their rebuild is
always tried again.

### RHI-D200: A generation is released whole

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D192 or RHQ15.

RHW9 read the loss mark before each step of a cleanup without saying whether the
release of a retired generation is one. With two to release and a quarantine
marked between them, an acquire could free the second or keep it for the life of
the process. The release of a generation is now a step: a reading comes before
it, and once begun it completes, as a destruction's does, since every use of its
objects was observed complete. A lost surface goes after a reading of its own.

One decision for all the generations that are ready would do as well, but would
hold a ready one back for another's fence. A destruction keeps its single
decision (RHW7): it answers once whether the window may go.

### RHI-D201: What round 31's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D192 or RHI-D196.

- A loss that only an attempt's last reading finds owes no report beyond RHG1's
  (RHW1): no native call failed, and `deviceLost` says it all.
- A reattachment whose first reservation fails returns `outOfMemory`, a loss of
  the new device meanwhile included: an attempt begins at its first native
  creation (RHW1), and there was none.
- That reservation needs no surface. RHW2 asks for the minimum or one more, so
  the presenter holds at most two images at once until the real number is read
  (RHW9).
- A present of an ended lease is refused before its command buffers are looked
  at, so it makes one report (RHW2).
- A discard's result is settled by its own consuming submission and the readings
  before it (RHW9). A loss another thread marks while the driver has the
  submission leaves `none`, accepted or refused for memory; the drain then
  covers the acquisition where it was refused (RHW7).

### RHI-D202: A far value may be refused early

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a driver of a supported device reports a small
`maxTimelineSemaphoreValueDifference`.

Vulkan holds the value of every signal and every wait of a submission within
`maxTimelineSemaphoreValueDifference` of the semaphore's current value and of
every outstanding wait and signal (VUID-VkSubmitInfo2-semaphore-03883 and
03884). Two things followed that RHQ3 did not say. A wait for a point long
reached is held to the limit too, and is refused like a far signal. And a
backend has to know which waits are still outstanding, which each is until its
submission completes (RHI-D271), and learns it only by observing them: a
record of every wait would grow without limit, and one of
fixed size keeps the lowest value of a group until the whole group has been
observed complete. It is never too high, so nothing past the limit reaches the
driver, but it can be too low and refuse a legal value.

RHQ3 allows that strictly past half the step, measured from the lowest value
waited for since the host last knew every submission that waits for the
timeline to be complete, so a program that
keeps within half the step is never refused. The review of R2's code measured
such refusals
at 60 % of a lowered limit (`rhi-review-d18302b22-r2a-code/`, G-4). It is no
programmer error, since the program cannot see the record, and the debug mode,
which reports errors, stays silent. The drivers at hand report `UINT64_MAX`,
which no value comes near.

### RHI-D203: Two readings at 4551ab8f7

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `4551ab8f7` the variants of P1 that
RHI-D197 had left unread, and agree with each other and the page on every
verdict it prints. Astra wrote its predictions down before it saw the other
reading. Both met the two readings of the extent, and the missing boundary
between two releases, beside the printed cases, which RHI-D198 and RHI-D200
settle.

Nobody has read what RHI-D198 to RHI-D201 add to P1, which the plan lists with
round 32.

### RHI-D204: An acquire is one list of steps

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D181, RHI-D192 or RHI-D200.

Since RHI-D179 nearly every review of the presenter asked in what order a
Vulkan acquire does its work and where it reads the loss mark. The answer was
spread over seven requirements, each round added a sentence to one of them, and
the next round found where it met another. RHW2 now lists the steps, and the
other requirements keep what a present, a discard, a destruction or the drain
shares with them.

The list adds one rule: a reading when the cleanup is done. A loss marked
inside the last release was found before the next native call in one
implementation and after the native acquire in another, which then left the
drain an acquisition to wait for.

Writing the list showed four places where two sentences did not agree or left a
choice:

- RHW9 had an acquire release every retired generation whose checks pass, and
  RHW5 had it name an out-of-date one as `oldSwapchain`. It is named: step 3
  leaves it to step 6, as RHW5's table of retired generations had it.
- RHW2 refused a request past the bound of the current swapchain, and RHW5
  rebuilt for a new extent, and a new swapchain has no image held. The bound is
  that of the swapchain the image is asked of, so it comes after the choice.
- A wait for queue zero's lock that runs out ended the acquire in RHW2, and
  RHW9 put the `outOfMemory` of a step before that `timeout`. The cleanup ends
  at whichever comes first, as at a refusal, so the two never compete.
- RHW3 judged the extent once the surface's predicates held, but a rebuild for a
  new extent cannot be chosen before the extent is known. It is read in the
  choice and judged in its old place.

### RHI-D205: Every acquire reads the surface's extent

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a frame profile shows the query.

Where a surface states an extent of its own, that extent decides whether the
swapchain still fits (RHW3), and it can change while the program passes the same
size. Read only when the passed size changes, or when a native call answers
suboptimal, the presenter grants a lease at the old extent for as long as the
driver lets it, and another implementation rebuilds at once. An acquire that
gets past its cleanup therefore reads it every time, and needs no state to
remember when it last did, or whether the surface states one.

The cost is one query for each frame: a round trip to the server on X11, none on
Wayland, whose surfaces state no extent.

### RHI-D206: Generations go in the order they were made

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
makes RHI-D184 exact; the order within a generation is in RHI-D211 · **Revisit
with** RHI-D184.

RHI-D184 orders a cleanup by the acquisitions, and a generation whose first
native acquire already found the surface lost has none. Which of two swapchains
goes first then decides which one a loss between them leaves. The release phase
goes by the creation of the generations, oldest first, which is the order of
their acquisitions wherever both have one.

### RHI-D207: What round 32's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D192 or RHI-D202.

- A rebuild is an attempt from its first reservation on (RHW1), so a loss
  marked while that fails gives `deviceLost`. A reattachment's first reservation
  comes before its attempt, and gives `outOfMemory` (RHI-D201).
- `paused` is an answer to the size passed, whatever the surface reports (RHW2).
- The reading before a release decides it (RHW2): a loss or a quarantine marked
  after that reading, before the first native call too, lets it complete.
- What the early refusal of a far value accepts and refuses is the same with
  the debug mode and without (RHV1), though only the debug mode needs the exact
  record to tell a mistake from an early refusal (RHQ3).

### RHI-D208: Two readings at a5b75492f

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `a5b75492f` the variants of P1 that
RHI-D203 had left unread, and agree with each other and the page on every
verdict it prints. Astra wrote its predictions down before it saw the other
reading. Both met three gaps beside the printed cases, which RHI-D204 to
RHI-D206 settle.

Nobody has read what RHI-D204 to RHI-D207 add to P1, which the plan lists with
round 33.

### RHI-D209: A cleanup's waits are chosen on entry

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D204.

RHW2 spares an acquire its waits where the program's own leases alone exceed a
bound, and the list named the bound of step 7, which is that of a swapchain
chosen only in step 5. The presenter decides from what it knows when the call
begins: the swapchain that can grant then. If its extent turns out to have
changed, the acquire has given up a wait it could have used, and loses nothing
else. A lock that is not free counts as a
wait that ran out, so the call ends there.

### RHI-D210: The claim on the window is parked too

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D169.

A loss inside the release of a lost surface leaves an attached presenter with no
swapchain and no surface. RHW7 parked a presenter's native state and said
nothing of one that has none, so its destruction could report parked or
released, and the window be taken or free. Whether a semaphore is left over
decided it, which is the library's business. The claim on the window now goes
with the device whether or not native objects are left: a program reads one
answer from the device's state and the borrow. A detached presenter keeps its
own rule, since its window belongs to no device any more.

RHW7 states the answers as a table, and the sentences that gave them one by one
are gone.

### RHI-D211: What round 33's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D204 or RHI-D206.

- Within a generation the checks and waits of its release go by the order of
  the acquisitions (RHW9), as RHI-D184 had it for every phase; RHI-D206 had
  ordered the generations and dropped that.
- A generation's semaphores and fences **may** be kept for reuse when its
  swapchain goes (RHW2), as RHW5 asks.
- The read of the extent does not name the present mode, since the surface may
  no longer offer it. The image counts for the mode are asked for once RHW5's
  checks hold (RHW2).
- Swapchains released after a drain have no order among themselves (RHW7):
  nothing between two of them can fail or be decided otherwise.
- A loss marked while the extent is read is found after the first slice of the
  native acquire. A reading in between would only save the drain one batch.

### RHI-D212: Two readings at f72eac39b

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `f72eac39b` the variants of P1 that
RHI-D208 had left unread, and agree with each other and the page on every
verdict it prints. Astra wrote its predictions down before it saw the other
reading. Both met the presenter left with no native object, which RHI-D210
settles.

Nobody has read what RHI-D209 to RHI-D211 add to P1, which the plan lists with
round 34.

### RHI-D213: The point is looked at before the fence

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
makes RHI-D184 and RHI-D211 exact · **Revisit with** RHI-D184.

A presented frame owes a release two proofs, its submission's point and its
present fence, and neither implies the other. RHI-D184 ordered the acquisitions
and not the two proofs of one. With the point's look refused for memory and the
fence's answered with `VK_ERROR_UNKNOWN`, one reading gave `outOfMemory` and a
live device, another a lost device.

- The second phase observes the points of the presenter's own consuming
  submissions alone. A frame's point belongs to the release, in the fourth.
- There the point comes first, since a refusal for memory is the milder failure,
  and the fence is looked at even if the point was not reached: both are due, and
  a poll that misses stops no other step. A lease of the generation still held
  puts off its release, not these looks, as RHW2's "every retired generation" had
  it.
- A generation that still grants has no fourth phase, and RHW5 reuses its
  semaphores and fences on the same proofs. They are looked at in the third, in
  the same order. Nothing waits for them, since the native acquire already waits
  for an image.
- No native return is owed for an enqueued present: the window system has the
  image, and its fence tells when the state is free.

### RHI-D214: What round 34's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D204, RHI-D209 or RHI-D210.

- A failed read of the extent is reported to the callback like a rebuild's
  failure, though no rebuild is under way (RHW2, step 5).
- An acquire ends at no reading of the loss mark the list does not name (RHW2):
  one more after step 5 would save the drain a batch and make two records of
  native calls right.
- The bound that the choice of the waits goes by counts the leases of the
  swapchain that can still grant, and no older ones (RHW2, step 2). A cleanup
  that asks for nothing may return `timeout` before the timeout is used up.
- A quarantine before the decision of a destruction outranks a loss in RHW7's
  table, whichever row the presenter came by.
- Parked presenters are released by connection, and so in no order of their
  destroys (RHQ8). A claim with no native object behind it is parked state too
  when the device is destroyed (RHV4).

### RHI-D215: Two readings at 67551788f

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `67551788f` the variants of P1 that
RHI-D212 had left unread, and agree with each other and the page on every
verdict it prints. Astra wrote its predictions down before it saw the other
reading. Both asked which proof of a presented frame comes first, which
RHI-D213 settles.

Nobody has read what RHI-D213 adds to P1, which the plan lists with round 35.

### RHI-D216: A present's own proofs are a later call's

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
makes RHI-D180 exact · **Revisit with** RHI-D180 or RHI-D213.

RHW9 gave a present and a discard the "older" work, and also three phases "for
each acquisition". A fault met once by the first look at a fresh frame's point
then came out of the present's cleanup in one implementation and of the next
acquire in another. Older now means that the lease ended in an earlier call. A
call that has just submitted can hardly find its own work done, so the look
would cost a native call and prove nothing.

### RHI-D217: An acquire makes the set it lacks

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D213 or if a presenter is seen to grow without an end.

An acquire needs a semaphore that no earlier cycle still uses. The bound of step
7 counts held images, and an enqueued present holds none, so frames whose fences
are late can use up any number of sets while images are still ready. RHI-D213
forbids the wait for those fences, and a `timeout` with an image ready would be
a refusal that no rule gives. So the acquire makes another set, before it
requests an image, when a failure can still be undone: nothing has been acquired
and nothing has to be consumed.

A failure gives what one in a rebuild gives, since the same objects are made.
What the cycle's submission and its destruction need is reserved with the set,
and both still allocate nothing.

### RHI-D218: A usable swapchain waits for no retired one

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
adds to RHI-D209 · **Revisit if** retired swapchains are seen to pile up.

An acquire with a budget could spend it on the proofs of a retired generation
while the new swapchain had an image ready, or look once and go on. RHW5 is
retirement without waiting. In a resize every frame retires a swapchain, and a
window that is hidden may never signal its last fence, so the wait would cost
each frame its whole budget and gain it nothing.

So the cleanup waits only for what can change the result. The proofs of a
retired generation do so when nothing can grant until it is gone: the surface is
lost, or the presenter recovers. A consuming submission's point also does when
its image is the one past the bound. What a look misses stays due, and a later
call looks again. Queue zero's lock is apart: without it the cleanup ends and
the acquire returns `timeout`, so giving it up early gains nothing.

The cost is memory: a retired swapchain stays until a later call finds its
proofs, as it did for an acquire with a timeout of zero. RHW2 states the choice
as a table, RHI-D209's two conditions its first rows.

### RHI-D219: What round 35's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D213 or RHI-D218.

- The release phase takes the generations that are retired when it begins
  (RHW2, step 3). An image's return that finds the surface lost retires the
  swapchain that could still grant, so a fence can be looked at twice in one
  acquire.
- A frame's point needs no look where the program has observed it (RHW9): an
  observation is the same whoever made it (RHQ4).
- The rule that a slice which reached nothing is no `timeout` has its exception
  at the cleanup's lock alone (RHW2). The native acquire goes on for as long as
  the timeout lasts.

### RHI-D220: Two readings at 06c1dbb0b

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `06c1dbb0b` the variants of P1 that
RHI-D215 had left unread, and agree with each other and the page on every
verdict it prints. Both had seen the page's results in the diff first. Both
asked about a present's own proofs and about the semaphores an acquire lacks,
which RHI-D216 and RHI-D217 settle.

Nobody has read what RHI-D216 to RHI-D219 add to P1, which the plan lists with
round 36.

### RHI-D221: A set that was not completed is released at once

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
extends RHI-D192 to step 8 of an acquire · **Revisit with** RHI-D192 or
RHI-D217.

Step 8 released what a failed set had made, and RHQ8 and RHQ15 released nothing
before the drain, or ever, but for a list without it. With a loss or a
quarantine marked while the second object is made, one rule destroyed the first
and the other kept it; a result that is no memory failure marks the loss
itself. The pieces are as unused as those of a failed attempt, so they go the
same way and stand beside it in both lists. An older set is no such piece.

Making a set is no attempt: RHW1 would then read the loss mark after a success
too, which RHI-D214 has no place for. A set that is complete is the presenter's
native state, whatever was marked while it was made, and RHW7 says what becomes
of it.

### RHI-D222: A look may be a wait of zero

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D213 or RHI-D218.

A look at a fence or a point asks the driver for its state or makes a native
wait of zero; both find the same and neither blocks. RHQ9 records the argument
of every native wait, so a test that wants a fence absent from the record
refuses the second. P1 now asks two things instead: that each due proof is
looked at, and that no wait of more than zero is asked for it. A record stays
empty only where the page forbids the look itself: in a paused acquire, for a
fence that was never armed, in a destruction without its borrow and once a loss
has ended the cleanup.

### RHI-D223: What round 36's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D217 or RHI-D219.

- A test can choose how many sets of semaphores and fence a presenter starts
  with (RHQ9). The number in production is the implementation's: an acquire
  makes what is missing.
- A frame's point lies on the program's timeline, and the program **may** destroy
  that once it has observed the submission (RHG7). The observation is what the
  presenter needs of the point, so it is remembered when it is made (RHW9) and
  nobody asks a destroyed timeline again. The point of a consuming submission
  lies on the presenter's own timeline. RHG7 says that a timeline is in use
  while a presenter keeps it, and no page said how long: for one look, or one
  wait, on Metal too, where a drawable is kept until its frame's point is
  observed.
- P1 and oracles 10 and 29 state what their cases counted on: which lease was
  acquired later, that a creation failed for memory, that an image is ready,
  and that the debug mode's allocations do not fail.

### RHI-D224: Two readings at 5424ce0be

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `5424ce0be` the variants of P1 that
RHI-D220 had left unread, and agree with each other and the page on every result
it prints. Both had seen the page's results in the diff first. Both found that
the record of waits refused a legal look, and that no page said who releases an
unfinished set after a loss, which RHI-D222 and RHI-D221 settle.

Nobody has read what RHI-D221 to RHI-D223 add to P1, which the plan lists with
round 37.

### RHI-D225: A test refuses only what a requirement forbids

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D222, or when a presentation test gains an assertion of
absence or of an exact count.

Two cases of P1 refused a lock nobody forbids. RHG3 lets a backend keep a lock
over the device's own lists: a destruction without its borrow **may** take it to
park its record, and an acquire **may** hold it while it reads the surface's
extent. A destruction without a borrow attempts no lock of a queue, and no lock
of any kind is held across a native request for an image (RHW6).

Every assertion of absence or of an exact count in oracles 10, 22, 23, 27, 29
and 33 was then held against the requirement behind it, as RHI-D222 did for the
waits. An assertion **may** refuse what a requirement forbids, and nothing else.
Those that refused more now name what they mean: a second look at a proof, an
immediate try of a lock before the wait for it, a look before the first wait
that asks for time, a set of semaphores and fence made for a lease, a size set
again between two requests, and further detail to the diagnostic callback are
all legal.

### RHI-D226: What round 37's readers asked to have said

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D222 or RHI-D223.

- A native wait that only looks has no remaining timeout behind it, so a test
  build records zero for what it was converted from and for the converted value,
  as for its argument (RHQ9).
- A test can hold a native creation before the library sees its result (RHQ9),
  which is how P1 quarantines the device between a set's two objects.
- A frame's point can be observed without asking its timeline, through a join
  on another queue (RHQ4). P1 runs that case too: a presenter that remembered
  only observations made on the frame's own timeline would ask a destroyed one.
- P1 says which frame a timeline is destroyed after, whose looks name the fence
  alone, and that each frame in a row has an image ready.

### RHI-D227: Two readings at e0102dcc3

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the variants named open here.

Astra and a Claude model classified at `e0102dcc3` the variants of P1 that
RHI-D224 had left unread, and agree with each other and the page on every result
it prints. Both had seen the page's results in the diff first. Astra found that
two older cases refused a legal lock, which RHI-D225 settles.

Nobody has read what RHI-D225 and RHI-D226 change in P1, which the plan lists
with round 38.

### RHI-D228: A Metal request is the owner's, its call the thread's

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D120 or RHI-D225.

Oracle 33 refused any `nextDrawable` call made after an acquire had timed out,
while RHW2 leaves an outstanding request and its answer to a later acquire. The
acquisition thread can be slow to begin, so the one call a request gets **may**
start after the acquire has returned. The oracle now counts what the acquires
ask for, and asks of the thread one call for each request and none of its own.

The rest of the oracle was read for the same race, between the owner, the
thread and the window system. A lease no longer depends on how soon the thread
runs, a loss ends the requests from the reading that finds it, and only the
presenter's own references to a drawable are counted, since the layer and the
screen keep theirs as long as they like.

### RHI-D229: A narrowed test still catches what the page forbids

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D225 or RHI-D226.

Some assertions RHI-D225 and RHI-D226 had narrowed no longer caught a wrong
presenter, and a few never had. P1 now asks for the whole of what the page says:

- A presenter that remembers an observation only for the point observed, or that
  ignores joins, could pass, by looking at an older frame's point on the
  destroyed timeline or by having seen the proof itself. Two frames share the
  timeline now, and nobody else can have observed them.
- A window's listener is the program's code as an operation's callback is, so a
  display event is pending too, and every callback but the diagnostic one is
  refused.
- A conversion can be right once and take the last slice for the remainder
  after, so every wait that asks for time is checked, over two slices at least.
  Each is made with no lock held.
- Where nothing is to be rebuilt the surface stays as well as the swapchain.
- A present after an observed loss gives no API error of any kind.

That no lock of a queue is held across the query of a surface's extent is asked
by no requirement, and so by no test.

### RHI-D230: The lists' lock decides nothing

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a backend keeps something a call cannot do without behind that
lock.

RHG3 lets a backend lock the device's own lists under the rules of its other
locks, and RHW2 gives a result only to a wait for queue zero's. So an acquire
with a timeout of zero and an image ready could have answered `timeout` for a
lock the page need not mention, and a destruction whose wait a loss ends still
had a record to park.

The lock gives no result now. A call that may not wait, or whose wait has ended,
goes on without it: an acquire can reach its surface through the presenter, and
a destruction can mark a record made with the presenter as parked. The
timeout and the loss end a wait for this lock as they end any other.

### RHI-D231: A destruction's own failure marks both at once

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D179.

RHQ14 marks the device lost for an unmapped result, and RHW9 quarantines it
where a destruction meets one. A destruction that made the first mark and then
asked whether the device was live would park a state whose use nothing can
prove finished. Lost and quarantined are one mark there. A loss somebody else
marked before it parks, and a quarantine retains, as RHW7's table says.

### RHI-D232: Two readings at 0c4f4d05b

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the next round classifies the cases named open here.

Astra and a Claude model classified at `0c4f4d05b` the cases of P1 that RHI-D225
and RHI-D226 had changed, and agree with each other and the page on every result
it prints. Both had seen the page's results in the diff first. Both found
assertions that had become too weak, which RHI-D229 settles, and that no page
said what follows when the lists' lock is taken, which RHI-D230 does.

Nobody has read what RHI-D229 adds to those cases, which the plan lists with
round 39.

### RHI-D233: The last tests and wordings of the review

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D228 or RHI-D229.

None of these changes what a correct implementation does.

- Oracle 33 had only an upper bound on the requests a layer that answers `nil`
  gets, so an acquire that skipped a pause, or gave up at the first `nil`,
  passed. It now checks that each pause is completed before the next request and
  that a `timeout` comes no sooner than its budget. It asks for no number of
  requests and no punctual waking, since a slow thread changes both.
- A request follows a check that found the device live, so a loss in a pause
  stops the next one, and a request already allowed before the mark finishes.
  RHW2 says it in those words, since no acquire can see a mark made just after
  its check.
- A drawable left in the acquisition thread's autorelease pool is the
  presenter's reference as well.
- A present, a discard and a destruction look at the same proofs as an acquire,
  so P1 makes each of them after a timeline's destruction.
- The waits of both steps of an acquire's cleanup are made with no lock held:
  step 3 takes step 2's rules for waits. The sentence says it of both.
- What is left of `Duration.max` is without limit, so a record **may** name it
  whole or less the time that passed.
- A test build can hold the acquisition thread before a call, and shows an
  attempt at a lock from its start (RHQ9).

### RHI-D234: Two readings at d4c4701ba

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R5 runs P1's model.

Astra and a Claude model classified at `d4c4701ba` the cases of P1 that RHI-D229
had changed, and agree with each other and the page on every result it prints.
Both had seen the page's results in the diff first. Both found runs the tests
did not make, which RHI-D233 adds.

Nobody has read three of those: a present, a discard and a destruction of the
presenter after its frames' timeline is gone. They have the page's one answer
for every later look, and the plan keeps the item open for them.

### RHI-D235: A blend's bound follows from its operands

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
its bound replaced by RHI-D239 · **Revisit when** a device breaks the bound, or
R7 measures Apple's blending.

RHI-D105 let a blended result be one value further apart. R2's tests found a
16-bit float blend on RADV 8132 values away: a source of 2.2 × 10^−5 with an
alpha of 0.999997 over a destination of 1 gave 5.10 × 10^−4 for
2.55 × 10^−5. That is legal. Vulkan computes a blend with a precision no lower
than the destination's, so the alpha may be rounded to 16 bits first, and one
minus it then keeps only the rounding. The distance counted in values of the
result says nothing where the result is nearly zero.

RHG12 therefore bounds the error by what the operands can lose, which a test
computes for any factor and operation. The same bound holds for normalized and
sRGB targets, where one value further does not. With every operand and product
rounded to nearest in the format, source-over on 8 bits stays within that, and
other factors reach four values. In sRGB, whose steps near black are a
thirtieth of those near white, source-over reaches 14 values and other factors
more than 40.

A simulation drew operands for every pair of factors and the three operations,
rounded each operand either way and each operation to nearest in the format,
and compared the result with the bound: 16-bit and 11-bit floats came to 0.998
and 0.99 of it, sRGB to 0.97 and 8-bit normalized to 0.77. Two steps for the
arithmetic were too few only where both factors are one minus something, by
3.5 %, so those have three. Arithmetic that is kept to a float format and
rounds toward zero can pass the bound, by 45 % in its last step alone. Vulkan
does not forbid it, and the contract does.

Vulkan does not saturate an integer clear value: it casts an unsigned one to
fewer bits and leaves a signed one out of range undefined. The library
saturates it, and drops a fraction and a NaN first, so every path gives one
result. The clear value of an attachment
is four floats for every format, so a whole number above 2^24 may not be exact;
a shader writes such a value instead.

### RHI-D236: The capabilities each Vulkan path forbids

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
what RHP1 reports changed by RHI-D240 · **Revisit when** a heap-path shader needs
one of them.

RHP1 refuses a module that declares a capability the other path requires and
this one forbids, and RHP2 forbade none by name. R2 refuses three on the heap
path, `RuntimeDescriptorArray` and the two capabilities for indexing arrays of
sampled and of storage images non-uniformly. Slang's modules for emulated
heaps declare all three, and its modules for descriptor heaps none.

A GLSL module for descriptor heaps declares one of them where it marks an index
as non-uniform. Refusing it is right, since Vulkan asks that a declared
capability's feature be enabled (`VUID-VkShaderModuleCreateInfo-pCode-08740`)
and the heap path enables none of the three. Saying that it was built for
emulated heaps was wrong, so RHP1 now has a reason for each case.
`ShaderNonUniform`, which every Vulkan 1.2 device takes, is not among them.

### RHI-D237: Three refusals R2 had to choose a value for

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
its reports settled by RHI-D242 · **Revisit when** a depth-only
pass, such as a shadow map or a depth prepass, asks for a PSO without a fragment
stage.

- **No fragment stage.** RHP5 takes one fragment stage and did not say what
  leaving it out gives. Creation fails with `invalidArgument`. Vulkan and Metal
  both allow such a PSO, which writes depth alone, and no consumer asks for one.
- **A pitch RHC7 forbids.** It was a programmer error without a value, beside
  unequal ranges, which poison with `invalidArgument`. It now does the same.
  The check is a few comparisons, and its alternative a driver's undefined
  copy.
- **Timestamps.** A second write of one slot in one recording is an
  `invalidArgument`: Vulkan requires a query to be reset between two writes, and
  the slots are reset when a recording begins. A queue without valid bits gives
  `unsupported`, as every use a device lacks does.

RHC11 lists them all, and they come before the reservation is looked at, so a
full pool does not hide one.

### RHI-D238: What a pointer points to meets the schema too

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a shader language other than Slang takes its declarations from
a D struct.

R2's generator checked a pointer and not what it points to. A pointer to three
floats became one to a float in the shader and stepped by 4 bytes, not 12; a
struct with padding it does not declare got another stride; and of two structs
with one name in different modules only the first was declared, so the shader
read the second through the wrong one. Each gave wrong data without an error.

RHP3 held for every struct a shader reads through a pointer already. It now says
where that is checked, that an array behind a pointer goes into a struct, since
the shader language has no pointer to an array with that step, and that a
repeated name is an error.

### RHI-D239: A blend lies in the interval of its steps

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a device leaves the interval, or R7 measures Apple's blending.

RHI-D235 gave a blend one formula. Round 40 found that it has no value at a
source of 1 in a normalized or sRGB format, or at the largest float, since it
asks for a step past the last value. It also found a blend of exactly
representable inputs, every operation rounded to nearest, that is 2.37 steps
off where the formula allows 2.00: the result lay just under a power of two,
where the spacing doubles.

RHG12 now states the interval the formula stood for, each step rounded outwards
to the destination's values. An implementation that computes every step at that
precision, and rounds to either neighbour, is inside by construction, and
Vulkan promises no less. RHI-D235's exclusion of arithmetic that rounds toward
zero goes with the formula. Zero, one and the clamps need no rule of their own:
in a normalized format every step stays within 0 to 1, whose ends are values of
the format. A float step past the largest value may be infinite in one
implementation and finite in a wider one, so such a blend is unspecified.

Three million random blends for each of a 16-bit and an 11-bit float, 8-bit
normalized and sRGB, over every factor and operation, were rounded four ways:
each step to either neighbour in the format, to nearest in the format, to
nearest in 32-bit floats with a result converted to nearest, and not at all
until a conversion to either neighbour. All lie inside. A wider arithmetic that
misses a stored value by its own rounding and then truncates can fall one value
short, and is outside; Vulkan asks an implementation to round to nearest there.

The interval is wide enough to hide a wrong factor on poor inputs, a source
equal to its alpha among them. On the four rows of oracle 32 the intervals of
any two factors, 420 ordered pairs for a colour, and of any two operations, 20,
are disjoint in at least one row, in each of 8-bit normalized, sRGB and 16-bit
float, and so are those of the alpha wherever two alpha factors differ.
Source-over alone reaches four values of an 8-bit target and twelve of sRGB.

### RHI-D240: A refused module is described by what it declares

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D236.

RHI-D236 had RHP1 say that a module with a forbidden capability and without
`DescriptorHeapEXT` was built for the other path. Round 40 added
`RuntimeDescriptorArray` to a buffer-only heap module, which still validates and
cannot run on the emulated path, and the report would be false. The library
sees what a module declares and not where it came from. The report therefore
names the capability, the path and, on the heap path, the disabled feature, all
of which it knows, and lets the reader conclude the rest.

### RHI-D241: A creation with several faults may name any

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program has to act on the first of two faults.

A raster PSO with a mesh stage on a device without mesh shading and without a
fragment stage has to fail with `unsupported` and with `invalidArgument` at
once. So has one without a fragment stage that asks for an unavailable clamp of
its depth bias. An order among the two values would have both backends order
all their checks, a Metal archive's included, for a description that fails
either way. RHG1 therefore allows any value that applies, for every creation. A
test of one value gives a description with that fault alone. Presenters are
apart, since their values tell a program what to do next and RHW1, RHW2 and
RHW7 order them already. So is a lost device, where RHQ6 decides.

### RHI-D242: The one report is for a programmer error

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
made exact by RHI-D245 · **Revisit with** RHI-D155 or RHI-D237.

RHC11 gave every command refused for its arguments one report of the debug mode,
and RHV8 knows an API error only for what RHV4 lists. Two refusals were missing
there. A row pitch shorter than a row, or a slice pitch shorter than a slice, is
a programmer error like the other pitches, so RHV4 lists both. A timestamp on a
queue without valid bits is not: a program may find the lack by asking, as with
a mesh stage. It poisons with `unsupported` and the callback is told, and the
debug mode adds nothing. RHC10 had called it a command recorded in a wrong place
and now leaves it to RHC8.

### RHI-D243: One reading at a8db2a591

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a second reader classifies the three runs.

Astra classified at `a8db2a591` the three runs of P1 that RHI-D233 added and
RHI-D234 left unread, a present, a discard and a destruction of the presenter
after its frames' timeline is gone, and finds each legal and clean, as the page
does. It had seen the page's results in the diff. A second reader is still
missing, so the plan keeps its item open.

The destruction's fences were held until both had been missed, and a
destruction that waits for them in turn never looks at the second before the
first is let through. P1 now lets each through after its own first miss. Oracle
26 names the types that must compile beside those that must not, since a check
that refuses a struct with a pointer to itself would pass it.

### RHI-D244: Which inputs a blend's interval covers

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D239.

Round 41 found two inputs for which RHI-D239's steps give nothing: a value below
zero on the way, in a float format that has no negative values, and a NaN.
Three devices keep the sign until the result is stored, so RHG12 rounds to the
format's values and their negatives there and raises only the result to zero.

Every class of input, format, factor and operation was then listed, and each has
one answer. In range, zero, negative or above one, an input has an interval,
after the clamp of a normalized or sRGB format. Past a float format's largest
value, on the way too, the result is unspecified. A NaN or an infinity that the
component's blend uses makes it unspecified on every target. A destination alpha
the format lacks is one, as Vulkan substitutes it, which the page did not say.
Integer formats are not blended.

The source and the destination count as used under a factor of zero, since
hardware may multiply them, and zero times a NaN is a NaN, or skip the product.
A program that blends by zero over a float target with unspecified contents
therefore cannot rely on the result; it turns blending off instead. A constant
or an alpha that no factor names is never read, and the minimum and the maximum
read no factor at all. A NaN that is converted without a blend was unspecified
for a float target alone and is now for all but an integer's clear.

### RHI-D245: A lack of support hides no other error

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** another command can give `unsupported`.

RHI-D242 gave a command refused for a lack of support no report, while RHC8 and
RHV4 ask for one where its stage is `host`, whatever the queue. The lack is now
what goes unreported, and the command is checked for the rest like any that
poisons its recording.

Two commands can give `unsupported`, and each was set against every error RHV4
lists that it can have as well. A timestamp can have a wrong stage, one report,
also where the stage breaks the rule for the queue and the one for a render pass
at once. It cannot be a second in its slot, since the first has poisoned the
recording. A `drawMesh`, whose value on a device without mesh shading no page
gave, can be in a wrong place, without a bound PSO, or with an error in its root
or its declarations: one report for each, `unsupported` in every case. A command
after either, or after `end`, is dropped, and RHC11 and RHG1 say what is
reported of it.

The listing showed two errors with no rule. A slot its pool lacks is refused like
a second write, and may be reported beside a wrong stage. A `drawMesh`
with a vertex PSO, or another draw with a mesh PSO, is a programmer error (RHC4);
a compute and a raster PSO cannot be confused without breaking the rule for a pass
boundary or for the place of a command, which is the one report. On a device without
mesh shading no mesh PSO exists, so a `drawMesh` there is not reported for the
kind, or a lack of support would always be an error as well.

What a dropped draw would have reached through its root or a slot is not read:
its declarations are checked as far as its arguments and its PSO tell, and the
memory may still change before a submission that never comes (RHC2, RHG7).

### RHI-D246: Two readings at 124ce0690, and a pointer that closes a cycle

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R7 compiles the wire schemas with Apple's compiler.

A Claude model classified the three runs of P1 that RHI-D243 had left to one
reader. It derived them from the requirements, having seen part of the page's
result beside them, and agrees with astra, who read them again at `124ce0690`,
and with the page. Every trace has its two readings. Two wordings it found loose
are now exact: each fence is let through after the first look of the call under
test, and the destruction holds no lease.

Oracle 26 asks that a struct with a pointer to itself compiles. Slang 2026.20
fails on one for Metal, "circularity during codegen". Spelling the pointer that
closes the cycle as a 64-bit address, cast where it is used, gave Metal code with
the same layout in astra's probe. RHP3 fixes the layout and now allows that
spelling, and the test stays.

### RHI-D247: Four cases the second listing found

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D244 or RHI-D245.

Round 42 listed the blends and the recording errors again, independently, and
found one case without an answer and three with two.

- An sRGB format without an alpha, `r8Srgb`, gave no values to round a source's
  alpha or a constant alpha to. They are those of a linear 8-bit alpha on every
  8-bit sRGB format. Keeping the alpha exact would be tighter, and no API
  promises it.
- A slot the pool lacks, on a queue without timestamps, had to give both
  `unsupported` and `invalidArgument`. The lack of support decides, whatever the
  slot and the stage, as RHI-D245 has it, and each other error keeps its report.
- A timestamp at a mesh or a task stage was allowed by the queue on a device
  without mesh shading, where Vulkan forbids it. The device must offer the stage
  too, as a barrier's effective stages already require.
- RHC4 asked for a report of every `drawMesh` without a mesh PSO, and oracle 29
  for none on a device where no such PSO can exist. RHC4 now says what RHV4 does.

### RHI-D248: A render pass and a PSO that do not fit it

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
its pass rules extended by RHI-D250 and RHI-D251 · **Revisit with** RHC3 or RHI-D242.

The reviews of R2's code found two mistakes the pages did not name. A view of a
depth texture given as a colour attachment reached the driver, and the values by
which R2 refuses a pass without attachments, with too many or with an area
outside them were its own choice. RHC3 now states the rules of a pass and one
value, which every build returns: the checks are cheap and made once a pass.

A PSO whose targets differ from the pass's was seen by Vulkan's validation layer
alone. Vulkan forbids it, and RHC4 now does for every backend: a Metal 4 pipeline
names no depth or stencil format, but one API has one rule. It is checked for
each draw, so it is the debug mode's to report and poisons nothing.

### RHI-D249: The framebuffer limits are checked at selection

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a device the library wants reports less than 8,192.

RHG9 promises attachments of 8,192 texels a side. Vulkan 1.4 promises that for
an image and 7,680 for a framebuffer, and an image made to be attached is held
to both. A device between the two would pass selection and refuse the texture.
No owned device is one, so the limit becomes a condition of selection, where it
fails with its name.

### RHI-D250: What a pass does to its attachments

**State:** accepted (author, under the owner's delegation of 2027-01-02), its
subresource as RHI-D253 defines it ·
**Revisit with** RHC3, or when R7 measures a partial pass on Metal.

RHC3 said which attachments a pass takes and not what it does to them. Round 44
found three programs with two results, and a listing of every field against both
native APIs found six more.

- Two colour slots on one subresource both clear it, and nothing orders the two
  writes. The slots are disjoint by texture, mip level and slice. Refusing a
  texture attached twice would forbid two slices of an array.
- Vulkan's operations stay inside the render area, and Metal's act on the whole
  attachment. The area wins, since a painter that redraws a part relies on the
  rest, and a full pass pays nothing for it (RHB21).
- A depth clear outside 0 to 1 is invalid in Vulkan. It is saturated like an
  integer clear, and is no error.
- Vulkan gives no result for an infinity as a clear value, where the table of
  RHG12 promised a clamp. A colour's is unspecified, like a NaN's.
- Vulkan skips the operations of a resumed segment's beginning and a suspended
  one's end. The pages say so now: a clear that ran in each segment would lose
  the draws of the one before.
- Neither API has an operation for an aspect the format lacks. It is ignored.
- A store writes, also after a pass that drew nothing, so an attachment cannot
  be read by a shader of its pass, a depth one that no draw writes included.
  Vulkan has a store operation that does not write. It waits for a painter that
  needs it.
- Vulkan skips a depth or stencil test of an aspect the pass lacks, and Metal's
  validation refuses it. It counts as off, and the state object, made before
  recording, holds what Metal needs.
- Vulkan writes no depth while the depth test is off, and Metal keeps the two
  apart. Vulkan's rule holds.

### RHI-D251: A pass begins outside and ends inside

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHC10 or RHC11.

RHC10 placed every command but the two that open and close a pass. Vulkan
forbids a begin inside a pass, an end outside one and the end of a command
buffer with one open. The recorder keeps a flag for the setters already, so
every build refuses the three with `invalidArgument`, at no cost, before the
driver sees them. The place and the description are two rules, so a malformed
begin inside a pass is two errors.

### RHI-D252: A command that names an ended lease poisons

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D151 or RHI-D155.

RHW2 asked for a report of a command that names an ended lease's handle, and did
not say what becomes of the command in a recording that never held that lease.
It is dropped before every other check, since nothing else about it can be
judged. The reviewer proposed that it save no failure. Then `end` succeeds, and
a frame without that pass or that copy is submitted with nothing to say so, which
is what RHC11's poisoning prevents. So it poisons with `invalidArgument`.

A recording poisoned before keeps its first value, and one already ended its
own. One that holds the ended
lease itself also keeps its result, success included: it is good only for
discarding, its `submit` is the error of RHW2, and the tests of RHI-D145 and
RHI-D151 stand. The debug mode alone sees the handle, so it alone poisons. That
changes nothing a correct program observes (RHV1).

### RHI-D253: What a subresource is

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program needs two depth planes of one level in one pass.

The pages spoke of a texture's subresources and defined none. RHI-D250 let two
slices of one mip level share a pass, and a slice of a 3D texture is a depth
plane, so two planes passed where Vulkan has one image subresource. Its loads
and stores may read and write back all of it, whatever part the view selects.
The same question stood for two passes, or two copies, over different planes
with no barrier.

One definition now serves the slots, the barriers, the initialization and the
debug mode: a mip level of an array layer, a face being a layer, with all its
aspects, and all planes of a 3D level together. This is the library's rule and
is stricter than Vulkan's text, which forbids overlapping memory and does not
say that two planes overlap. A program pays one barrier between two planes; the
other reading would let it rely on a driver that touches only the plane.

The aspects are one because a pass always attaches both, and a Vulkan device may
write one while it stores the other (`separateDepthStencilAttachmentAccess` is
false on any device that does not say otherwise).

### RHI-D254: A pass orders its own attachment accesses

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHS2.

RHC3 made the load or the clear and the store accesses of their own, and RHS2
ordered only draws. A pass that clears, stores and draws nothing was then a pair
of writes that nothing orders and no barrier may order. Vulkan orders the three
for each attachment, and Metal does inside one encoder, so the contract gives
that dependency and the debug mode finds no pair there.

Outside the pass RHS1 holds to the letter. A barrier before a pass that loads
and stores names the read and the write. Vulkan would take the read alone, since
the load orders the store after it. To allow that, the tracker would need a rule
for a chain through an access, and the barrier costs the same either way.

Metal loads and stores the whole attachment where a pass covers a part (RHB21).
Those accesses are the backend's to order, or one program would need more
barriers on Metal than on Vulkan.

### RHI-D255: A suspended pass is a chain in the submission

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHC5.

RHC5 asked for the same description and for nothing between the segments, and did
not say who notices, when, or what the same means. Only the submission knows the
order, since the segments may be recorded on several threads, so the check is
made there, over the flat sequence of its commands.

- The views are compared as handles, in order. Two views of one subresource
  overlap for RHC3, and Vulkan still asks that a resumed segment's match.
- The area is compared as resolved, so 0 × 0 equals the extent it stands for.
- A clear value is compared as passed, before any saturation, by its bits, so a
  NaN equals itself. Only a clear that is made is compared.
- A broken chain is the debug mode's to report and no build need refuse it. A
  refusal would make every `submit` walk its passes for an error that a program
  makes while it is written. It is one error for the submission, since a chain
  broken once has no reading of what follows.

### RHI-D256: Every object is of the call's device

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** objects can be shared between devices.

Nothing said that a pass's view, a PSO or a texture must be of the recording's
device. It is a precondition of every call, like a live handle, and not a new
refusal: a comparison for each object of each command buys nothing for a program
with one device. The debug mode compares, and reports one error a call. What
`submit` refuses stays refused, and a build **may** refuse more, as R2 does a
texture heap of another device. A GPU
range names no object: RHM4 judges its address by the heaps of the device.

### RHI-D257: What every argument may be

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a slice finds an argument these rules do not reach.

Three rounds found a case the pages had not decided and the prototypes' code
had. A listing of every function of the library's interface at `0694704b8`, with
each class of value each argument can have, found the rest. General rules
in RHG1 answer most, and take what the code of R2 does where it does something
sensible; where neither it nor a driver guards against a mistake, the debug mode
reports it and no build pays for it.

- A null handle had no rule: destroying it does nothing, a command that names
  it poisons, and any other call fails.
- A device, a pool or a command buffer that is null had none either, and is a
  precondition.
- An index past the end, a level or a slot an object has not and an offset off
  its alignment had no value in a creation or a descriptor's write, and are
  `invalidArgument`.
- A heap or a capacity past the driver's largest had none, and is
  `outOfMemory`.
- A format that only this device cannot read was not told from one that no
  texture allows: the first is `unsupported`.
- A count of zero was settled for an indirect draw alone, and now for every
  count.
- A breach that no build refuses had no promise: a build may run it or refuse
  it, as R2 does for an empty region and a wrong timestamp stage.
- A zero pitch, stride, level count and slice count have the meaning the code
  gives them.
- A draw's indices past their range, an indirect range too short or off its
  alignment, and a wrong stride were rules without a report.
- Counts of workgroups and records had no limit: the least that Vulkan 1.4 and
  its mesh shading extension promise is now every device's. Apple names none.
- A copy's texture without the usage for it had no rule.
- A shader that reads slots with no heap set had none.
- A negative timeout polls.
- A timestamp of a buffer never accepted, or past the pool's slots, reads as
  absent, and one of work still running is not to be read.
- A release without a completion is refused, and a retire queue is empty when it
  is destroyed.
- A live lease's handle in a plain `submit`, or in another lease's present, was
  forbidden and not reported; a further view of a lease's texture is null, which
  leaves the lease one view to end.
- A depth clear is saturated without losing its fraction, which RHG12's "in the
  same way" left open.

### RHI-D258: Index input is no mesh stage

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** section 3 of the commands.

The order read "`indexInput`, then `vertex` (or `task` and `mesh`)", which puts
the index fetch before a mesh draw or does not, as one reads it. Vulkan has two
pipelines: the primitive one goes from the indirect read through the index fetch
to the vertex shader, and the mesh one from the indirect read to the task shader
([their order](https://docs.vulkan.org/spec/latest/chapters/synchronization.html#synchronization-pipeline-stages-types)).
A mesh draw takes no indices, so a barrier to `indexInput` does not hold it, and
two chains cannot meet there. The widening of RHS1 follows each pipeline.

### RHI-D259: An empty command records nothing

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program needs an empty command to hold what it names.

RHG1 said of a count of zero that the command is checked and "makes no access",
and RHV2 that every dispatch reads its root, so a dispatch of no workgroups
after a write of its root was a hazard to one reading and clean to another.
At a full pool it failed or did not.

The command is checked as it is recorded and then is no command: no space, no
use, no access, no coverage, and nothing between two segments of a suspended
pass. The checks stay, so a program whose counts happen to be zero in a test
still learns of its wrong PSO. Only a count that the call gives decides it. A
record that holds a zero is still read by the GPU, and the library never reads
it.

### RHI-D260: What the debug mode knows of an indirect command

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the debug mode can read GPU memory after a run.

RHV4 asked for an error where a range is too short for the draw's indices, and
RHC2 and RHV3 forbid reading a record that the GPU wrote. Two draws that differ
only in such a record look the same as they are captured, so no check can tell
them apart. The debug mode therefore judges what the call gives, and the record
is the program's. That holds for a record the host wrote too, or a program would
be told of one mistake and not of its twin.

The index range of an indirect indexed draw counts as read whole. It is what the
program says the draw may take, and the exact bytes are not known. A program
that writes an unused part of it meanwhile passes a shorter range, or orders the
write.

### RHI-D261: A barrier is judged as it is given

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHS1.

A barrier that names `shaderRead` at `transfer` is a mistake, and one that names
it at `fragment` on a compute-only queue is legal and orders nothing there
(RHI-D78). Once the stages a queue lacks are taken away, the access kinds of
both are the same: none. Every rule read the barrier after that, the one that
finds the mistake too, so it could not. That one rule now reads what the program
wrote, and every other what is left.

### RHI-D262: Slices are layers, and planes are depth

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program needs a copy between a 3D texture and an array.

A region had a run of slices and an extent in three dimensions, and a render
view calls a depth plane a slice, so the planes of a 3D region could be counted
as either. They are its depth. A region's slices are array layers, of which a 3D
texture has one, and the positions and the filter of a blit go through the
planes as they go across and down.

A copy or a blit between a 3D texture and another is not offered. That is this
library's restriction. Vulkan maps planes to layers in a copy, and in a blit
only with `maintenance8`, without which a 3D side leaves the other one layer
([its
rules](https://docs.vulkan.org/refpages/latest/refpages/source/VkBlitImageInfo2.html)),
and Metal's copy takes one slice of each side with a size in depth, so a backend
would have to split it. No program of ours asks for it.

What a blit reads and what it writes are compared as sets of subresources, and
what a copy does as texels, in every subresource both sides name. Comparing the
slices pair by pair let a blit read a slice that another pair of it writes.

A command whose regions are wrong is one error, like a pass that RHC3 refuses:
one bad number breaks several of these rules at once.

### RHI-D263: Each stage with workgroups has its size

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a Metal library is found to record the size.

RHP4 spoke of a compute PSO. A mesh and a task shader run in workgroups too, and
Metal's mesh draw takes the size of each
([its parameters](https://developer.apple.com/documentation/metal/mtl4rendercommandencoder/drawmeshthreadgroups%28threadgroupspergrid%3Athreadsperobjectthreadgroup%3Athreadspermeshthreadgroup%3A%29)).
The rule now holds for every such stage.

A size left at zero had no meaning where the binary carries none. Any guess runs
another number of invocations than the shader was written for, so the creation
fails. A program that means to run on Metal therefore states every size, and
Vulkan checks it against the module.

### RHI-D264: The largest value of a timeline

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHQ3.

RHQ3 said that a timeline whose next value would pass 2^63 − 1 is replaced, and
no page said what happens to one that is not: the debug mode's list had a value
that does not increase and one too far away, and a signal one past the limit is
neither. The limit now bounds the initial value and every signal, in every build
like the rest of RHQ3.

It does not bound a host wait. Waiting for a value that never comes is what a
timeout is for, and refusing it would give one more result to a call that can
already say `timeout`.

### RHI-D265: A cube's view starts at a cube

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program needs a cube made of two cubes' faces.

"Whole cubes" can be counted from the view's first slice or from the texture's.
Vulkan counts from the view's, so slices 1 to 6 are a cube there, of faces from
two of the texture's. The page names a slice of a cube array as a face of a
cube, so a view keeps the texture's cubes. A program that wants others makes the
texture so. A region and a render view still take any slice.

### RHI-D266: Where a general rule met a special one

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a round finds another.

RHG1's rules for every argument were read against each requirement with a case
of its own, and each oracle that says "every", "only", "all" or "never" against
its requirement. These disagreed:

- "A command that names a null handle poisons" counted a pass without a
  depth-stencil attachment.
- A retire queue took a release offered after a loss was observed, while a call
  that starts then does nothing (RHQ5). It refuses it, and the program keeps
  what it can now destroy itself. A free of R4's allocators goes the same way
  before the drain, and after it frees at once, as RHM10 said.
- Oracle 30 let no refused argument but a size reach the driver, and counted
  among its cases arguments that are valid, queries that decide the refusal, and
  a null device. It tells the three apart.
- RHC10 forbids a shader the whole texture its pass attaches, and no page said
  that the debug mode does not report it for another mip level, which conflicts
  with nothing.
- A write mask is a byte with four bits that mean something.
- "Present wait" in RHW6 was no call of the interface.
- A command or a point that breaks several rules for one thing, its regions, its
  access kinds, its signalled value, is one error, as for a pass and a
  timestamp's stage.

### RHI-D267: What a count of zero asks of a range

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHC6.

RHG1 said that a count of zero needs no index, and RHC6 that an index range
holds `firstIndex + indexCount` indices. A draw of no indices that starts at 7
then needed seven or none, and a draw of three indices and no instances three or
none. Neither fetches one, so both need none, and an indirect command of no
records needs no argument bytes, which a length computed from `count − 1` would
get wrong by wrapping.

Nothing else of such a range is waived but the heap it lies in: an address off
its alignment and a stride below the record are mistakes that do not depend on
the count, and a program learns of them while its counts are still zero.

### RHI-D268: The points of one submission

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHQ3.

RHQ3 compares the points of one submission with each other, and the debug mode's
list named only the counter and what earlier submissions left. A submission at
the counter's 2 that waits for 1 and signals the step plus 2 is refused for the
distance between its own two points, and a checker found one error, two or none.
Each point of such a pair is wrong beside the other, and an error belongs to a
point, so there are two. Where only an earlier submission's value is too far
off, the submission's one point has the one error.

The same list spoke of a wait for a point that no submission signals. A timeline
at 0 on which 2 is to be signalled passes 1 without a submission that signals
it, and a wait for 1 ends there. Vulkan and Metal take it, and it cannot wait
for ever, which is what the rule guards against. It is allowed, and what it
orders is read from the value asked for: nothing, if no submission signals 1 or
less. A program that wants the work of 2 waits for 2.

### RHI-D269: A broken chain is not replayed

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHC5.

A suspended pass loads once and stores once. Where its chain is broken, whether
two of its segments are one pass or two is not known, and a replay that takes
them for two finds their stores in conflict. One checker then reports the
chain's error, another the error and a hazard. The error says what is wrong, and
Vulkan promises nothing of the work, so there is nothing to replay. The
submission leaves no accesses behind either, and a hazard with a later one is
found once the chain is whole. Its initializations count (RHI-D272).

### RHI-D270: A record of no work keeps its bounds

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** every supported device has `robustBufferAccess2`.

A direct draw with a count of zero is dropped before the driver sees it, so its
first index does not matter (RHI-D267). A record is read by the GPU, and the
library does not know what it holds. Vulkan asks of each that the sum of its
first index and its count, in bytes, fits the bound range unless
`robustBufferAccess2` is enabled, a count of zero of indices or instances
included
([the rule](https://docs.vulkan.org/refpages/latest/refpages/source/VkDrawIndexedIndirectCommand.html#VUID-VkDrawIndexedIndirectCommand-robustBufferAccess2-08798)).
The backends do not require that feature, and the library can neither bind past
the heap nor read the record to leave it out. So the program keeps the bound. A
program that culls by writing zeros writes them for the first index too.

The other records were read for the same kind of rule. Each dimension of a
[dispatch's](https://docs.vulkan.org/refpages/latest/refpages/source/VkDispatchIndirectCommand.html)
has its limit, whatever the other two are. A draw without indices has none but
for a first instance, which needs a feature the backends require, and `drawMesh`
has no indirect form.

### RHI-D271: A wait counts until its submission completes

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHQ3.

RHQ3 held a new value within `maxTimelineStep` of what an accepted submission
"still waits for". A wait for a value already reached is satisfied as it is
made, so to one reader it bounded nothing, and to another it did while its
submission was held back. Vulkan counts every outstanding wait, and a counter
past the value does not show that the queue has come to the wait. What does is
the completion of the submission that waits, so its value counts until then.

Complete is what the submission's own completion point says, whether or not the
program has observed it. A backend that has not looked may still refuse early
under RHI-D202, and a debug mode that reports an error looks first.

### RHI-D272: An initialization in a broken chain counts

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D269.

RHI-D269 leaves nothing of a submission whose chain is broken, and an
initialization is a write, so the next use of a texture initialized there was a
second error, for a missing initialization that the program had recorded. The
chain's error is the one the program made.

An initialization does two things. It is a write, which could hide an older
access or meet a later one, and that is left out like the submission's other
accesses. And it says which texture holds the bytes: its own, and no longer an
older one placed there (RHM9), whose slots it invalidates (RHD8). That is known
however the passes end, and it counts. The uses in the submission itself are not
judged, and a texture that only they used has its error at its first use in a
submission that is replayed.

It counts as in any other submission: from before the native call, so that a
thread which has seen the point finds it, and not at all if the submission is
rejected (RHI-D142). The older texture is then still the one over the bytes. A
texture that was replaced before stays so, and its initialization there takes
the bytes all the same (RHI-D280).

### RHI-D273: The debug mode's lock is the last

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the debug mode's lock is contended enough to change what a
program observes.

RHG3 listed the library's locks and had none for the debug mode, and forbade
one on the recording path. What that mode tracks is the device's, and every
thread that records, submits, observes or destroys reaches it. So it has a lock
of its own, only where the mode is selected.

It comes after every other lock, since a submission reaches the tracker with its
queue's lock held. Nothing that can wait happens under it: no native call, no
program code, a report to the diagnostic callback included, and no other lock.
That is why a presenter's wait for it needs no deadline, unlike one for a lock
that a native call may hold up. The caller is pinned for it while it is held,
and no longer (RHI-D281).

### RHI-D274: A barrier after a wait serves the host

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHS3 or RHS5.

One queue writes, another waits for it and has a barrier to the host, and the CPU
observes the second's point and reads. RHS3 asked the writer's own submission for
the barrier, while RHS1 and RHS5 carry the write to this one.

Vulkan carries it too. A semaphore's signal covers
[all memory access performed by the device](https://docs.vulkan.org/spec/latest/chapters/synchronization.html#synchronization-semaphores-signaling),
so the write is available to the device's domain from then on. The wait orders it
before every later command of its queue, and a barrier whose first scope holds one
of those stages chains with the wait. A barrier to `HOST_READ` makes
[what is available in the device's domain](https://docs.vulkan.org/spec/latest/chapters/synchronization.html#synchronization-dependencies-available-and-visible)
available to the host's, whichever queue wrote it, so its own source access
adds nothing. With no stage before it, or with the host's alone, which a wait does
not reach, it does not chain with that wait, though it may with a barrier before it
that names `host` (RHS1).

What the CPU observes is the point of the barrier's submission. The writer's
point says only that the write is over. Metal has one queue, and so the case
of RHI-D298 alone.
The CPU needs no invalidate of its own, since every mapping of RHM2 is
coherent.

### RHI-D275: Only a whole write subsumes

**State:** accepted (author, under the owner's delegation of 2027-01-02); of a
pass only its end subsumes (RHI-D278), and a read ends a read (RHI-D282) ·
**Revisit with** RHI-D135.

RHV3 drops an access once a later write over all its bytes is ordered after it,
and a pair that it drops is not reported. So how many reports a program gets
depends on which writes count as over all the bytes, and the page did not say.

A texture's accesses are compared by the subresource, and one that touches a few
texels conflicts with everything in it. It does not follow that it ends what came
before: the texels it left alone still hold the older write. So only a write
of the whole does, as the command gives it or the declaration does. The
operation that ends a render pass counts as whole because RHC3 makes it so,
with any render area.

An entry is one access with all it touches, and leaves the history whole or not
at all. Splitting it would spare a report here and there, and cost an entry for
each overwritten piece.

### RHI-D276: A declared pointer into no heap

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D35.

RHP11 keeps an access within the heap its pointer points into, and RHV4's list
did not name a declared pointer that leaves it. It does now, under the rule of
RHI-D35 that every other declared access follows: an API error where the
declaration is exact, since the shader does make the access, and a possible
hazard where it is conservative, since it may not. That is one fault known with
more or less certainty, not two kinds for one.

A null pointer is how a root says that it has nothing there, and is read as
reaching nothing, whatever is declared. So a shader that follows one is outside
the debug mode's view.

### RHI-D277: A CPU access too early is a hazard

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHV8.

RHV4 listed a slot or memory written by the CPU while a submission reads it among
what the debug mode reports besides hazards. RHV8 says that a conflict is no API
error, and this is one: two accesses to the same bytes or slot, one a write, that
nothing orders. The entry is gone from the list, and RHV9 has the rule. It counts
like any other conflict, one report for each pair, the CPU's access
standing where a command would.

Freeing or destroying what a submission uses stays an API error, since it is no
access.

### RHI-D278: A pass ends what came before it as it ends

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D254 or RHI-D275.

A transfer writes a target, a barrier makes that visible to `colorWrite`, and a
pass clears it and draws with a blend. The draw reads the attachment and the
transfer's write is not visible to it, so they are a hazard. The clear had
already ended the transfer's write, and nothing was reported.

RHI-D135 lets a write end an older access because what is ordered after the one
is ordered after the other. Inside a pass that fails: RHS2 orders the draw after
the clear, and RHI-D254 chains nothing outside the pass through it. So nothing
ends by an access of a pass before the last of the pass has been checked. The
store, or the discard, that ends it then does, for the accesses of the pass
itself too, since it has their stage and comes last.

The page also did not say what a draw does to an attachment. RHG12 says that a
blend uses the destination whatever the factors, and that is the one definition.
What a write mask keeps, the draw has to leave as it was, so it depends on it
in the same way. A mask that selects no component of the format leaves nothing
to blend and nothing to write: the draw then does not access the attachment,
blended or not. A test that is on reads, whatever it compares: one that always
passes does not need the value, but no native API says that it reads nothing.

### RHI-D279: A copy accesses the bytes of its rows

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHC7 or RHI-D275.

A copy between memory and a texture is given a range, which bounds it, and a row
and a slice pitch. To one reading it accesses the range, and to another the rows.
The first finds a hazard in bytes that nobody writes, or, if it counts a copy
without gaps as a write of all the range, ends an older write in the unused
tail. So the rows are what it accesses, as the records are of an indirect
command (RHI-D260). The range is still what the length is checked against.

It is one access, and RHI-D275 holds for it whole: without gaps it ends what lies
in the bytes it writes, and with gaps it ends nothing, not even inside one
row. As a read, one with gaps ends another over the same bytes, such as that
of the frame before (RHI-D282). The tracker may keep it as a start, two
pitches and two counts.

### RHI-D280: A replaced texture stays so

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHM9 or RHI-D272.

RHM9 bars a texture for good once another was initialized over its bytes, and
RHV4's list had no error for using it. A checker could report each use, and one
that met a second initialization of the old texture could take it as done, as
never made, or as taking the bytes from the newer one without giving them to
the older. The pages say the last: the older texture stays replaced, since
nothing reactivates it, and the newer one's contents are gone, since the
initialization does write there. So neither is to be used.

One mistake is one report, for the texture and not for the use, as for a texture
never initialized. A conservative declaration does not prove a use, so the
possible hazard it gives does not spend the error that a certain use owes. Nor
does a use in a submission that is not replayed, or in a rejected one
(RHI-D272). A texture that was never initialized has nothing to lose and is not
replaced.

### RHI-D281: The debug mode's lock pins only while held

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D97 or RHI-D273.

RHG3 pins a caller for the whole of a call that may take a lock, so that no
other fiber of its thread runs inside the call. A recording call takes no lock
and is not pinned, and RHI-D97 lets a callback in it wait on a `Condition` that
another thread signals. With the debug mode the same call took a lock, was
pinned, and the same callback failed an assertion. RHV1 promises that the mode
changes no result.

So this one lock pins while it is waited for and held, which is long enough to
keep a fiber from suspending with it. What it guards is whole again at its
release, and the callback runs after that. A call pinned for another reason
stays pinned. Forbidding the wait everywhere would have been as sound, and
would take away what RHI-D97 allows.

Two more places needed a word. A declaration may give a size by a function of
the program's, which is program code: the replay captures the root first, calls
it without the lock, and then enters what it found. And an acquire with no time
to wait, which RHW2 gives an image if one is ready, would have waited for a
replay on another thread. Its tracker record is there beforehand.

### RHI-D282: A read ends an earlier read

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHS1, RHI-D135 or Q7.

Only a write ended an entry, and a program reads the same roots and static
buffers in every draw and writes the buffers never again. A correct one with two
such reads in each of 1,000 draws fills the default history of 2^20 entries in
about 520 frames, and then the debug mode sees almost nothing new.

A later read stands for an earlier one. Only a write conflicts with a read, and
a read then write needs execution order and no visibility. Every way to order
something after the later read orders it after the earlier:

- A barrier on their queue takes in every command before it in its effective
  stages and the logically earlier ones. Both reads are before it if the later
  one is, and have one stage, whatever that set is once widened. A chain begins
  with such a barrier. Their access kinds play no part.
- A wait covers the later read's submission and with it every earlier one of the
  queue (RHS5).
- An observation certifies the same prefix (RHQ4), and the CPU's write asks for
  nothing more (RHS4). RHS3's barrier to the host is for writes.

So whatever races the earlier read races the later one over the same bytes, and
the fix of that pair is the fix of the other. Descriptor slots are read and
never written by the GPU, and the third point alone carries them.

It fails where one of these does, and the rule stops there. Another queue or
another stage has an order of its own. A read that was conservative may not
have happened, so it stands only for one that is conservative too. A rejected
submission's reads never happened, and the earlier entries come back (RHI-D142).
Inside a pass RHS2 orders a store after a load and after nothing outside the
pass, so attachment accesses end only as RHI-D278 says. And a command that reads
bytes and writes them conflicts with the older read by its write, which is
checked before its read ends anything.

A pair goes missing where two reads raced one write, and the write keeps its
report. The reads of a program that repeats its frames no longer make the
history grow. Reads that never repeat or nest still fill it, and so do writes
that end nothing, such as a repeated copy that leaves gaps, and RHV8 says so
then.

### RHI-D283: One list of accesses

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a command is added, or with RHI-D260.

Round 50 and the builder's questions asked four times what one command accesses.
The answers stood on six pages, some nowhere. RHV10 lists every command and
every CPU access that the debug mode checks, so that the tracker, the model
beside it and the page count alike. Where a page has the rule, the row points
to it. What no page said is as R3's code has it, each of several sensible ways:

- A direct indexed draw reads the indices it takes, which the call gives. An
  indirect one reads its whole range (RHI-D260).
- Records with bytes between them are an entry each, and back to back they are
  one, as is a range of slots.
- A declaration over several stages is an entry for each, since each has its own
  order.
- A pass that loads depth and clears stencil reads and writes the one subresource.
- An argument in error takes no part, since where it lies is not known, and the
  rest of its command does; RHI-D284 has the pointer of which a part is known. A texture never initialized, or replaced, lies where it was
  placed, and takes part.
- A CPU access is checked as it is made and leaves no entry. What the GPU does
  later comes after it by its `submit` (RHS4), and the GPU's own older writes still
  need their order, so it ends none either.
- A copy of slots reads its sources on the CPU, and the GPU writes no slot, so
  only the slots written are checked.
- A root that the GPU wrote and the CPU wrote again, announced, is the CPU's.

### RHI-D284: A pointer past its heap takes part within it

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D276 or RHI-D283.

RHI-D283 let an argument in error take no part, since where it lies is not
known. Of a pointer that starts in a live heap and runs past its end that is
known: it lies there up to the end. A conservative declaration may do so in a
correct program, whose shader stays inside. Dropped whole, its write hid that a
later command's root may be the GPU's, and the replay followed the stale pointer
in it, called a size function on bytes still to be written, and missed the one
conflict between the two commands.

So the part within the heap is entered, with the report of the overrun beside
it. An exact declaration is treated alike. The shader does make that access, so
the bytes within the heap are as surely written, and the same root follows. Its
part is exact, and a write's ends what it covers, as of any exact declaration.
A conservative one is never whole.

A write that is only possible makes its bytes possibly the GPU's, which is
enough not to follow a root there. The cost is an incomplete coverage where the
shader did not write, and the other way round the replay would read the root too
early. A rejected submission wrote nothing, and a CPU write announced later gives
the bytes back.

### RHI-D285: What a presenter makes beside its swapchain

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D192 or RHI-D200.

The pages listed what an attempt makes as a surface, a swapchain, semaphores and
fences. A lease also needs a view of its image, and the layout changes that the
presenter keeps out of the program's sight need command buffers and a pool. Its
consuming submissions signal a timeline of its own. Each can fail to be made and
has to be released by somebody, so they are named: the views, the pool and its
buffers belong to their swapchain, are made after its images and go with it, and
the timeline belongs to the presenter on one device, is made by its first attempt
there and goes with its native state.

A rebuild reads a surface's capabilities twice where the program wants to copy
from a lease: once to check that, before any step that needs an extent, and once
for the extent. That is allowed, since a surface may have changed between the
two, and the later one is the extent. An acquire whose surface stays has read the
extent in step 5 and keeps that.

### RHI-D286: The presenter is a package of its own

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** a program without a window needs a part of it.

SPEC said that the core does not depend on the presenter, and its picture had the
presenter inside `sparkles:rhi` with an arrow to the window system. A package
depends on what any of its modules imports, so the two do not go together. The
presenter is `sparkles:rhi-present`, which depends on `sparkles:rhi`, and on
Vulkan on `sparkles:vulkan-wsi`. Metal's goes there too, since RHW1 to RHW9 give
both backends one set of results. What the device itself does for a presenter
stays in the core: the queue it reserves, the drain's batches (RHW7) and the
lease's place in the debug mode.

### RHI-D287: An Android window takes its presenter with it

**State:** accepted (author, under the owner's delegation of 2027-01-02);
R9's, which is not cleared, and what a reattachment does to the loss is open
there (RHI-D295) · **Revisit when** a program on Android has to keep a
presenter across a new window.

A lost surface is followed by a new one made from the window's handles, which
RHW5 takes from the creation. On Android that window is an `ANativeWindow` that
belongs to the activity's surface. When the surface goes, so does the window, and
the activity is given another. A surface made from the old one fails at best, and
once nobody holds a reference to it the handle points at freed memory.

Two ways could bring the new window in. A reattachment that carries it would have
to work on a live device, which RHW7 refuses, and to give the presenter another
claim, format and generation: that is a destruction and a creation under another
name. So it is those two calls. The device and all else on it stay. What tells
the program that the window went, and that the next one is there, is the
system and not Vulkan (RHI-D291). On every other window system the window
outlives its surface, and nothing changes.

### RHI-D288: The program orders a lease's end with its recordings

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D130 or RHI-D252.

RHI-D130 lets a recording that holds a lease's handles be open when the lease
ends, and RHG3 lets another thread record into it while the presenter's thread
ends the lease. Nothing said what happens when the two meet. Whether a
`beginRenderPass` names a live handle then depends on which came first, and the
image's view may be destroyed under it. A check inside the library would need a
lock on the recording path, which RHG3 forbids. So it is the program's order, as
it is for an object destroyed while another thread records it. A loss can come
from any thread and at any time, and needs none: it destroys nothing before the
drain, with which no recording call runs.

With that order, each case had its answer. A pass begun before the lease's end is
closed by it, and its `endRenderPass` is dropped without an error. One begun
after it names an ended handle, which is the program's mistake. The debug mode
reports it and poisons the recording. Without that mode a build need not notice:
a handle says nothing of its age, and the image may have been leased again under
the same one. A build that does notice and drops the command has a pass end with
none begun, and `end` returns `invalidArgument`, the value the debug mode gives.
That is one of the outcomes RHG1 allows.

### RHI-D289: The quarantine of a live device is one step

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D231.

RHI-D231 made lost and quarantined one mark where a destruction's own step
fails, and RHI-D192 has a loss marked before it park the state. Between the
reading that finds the device live and the mark there is time for another
thread's loss. A call that read, and then marked whatever it found, would
quarantine a device that the other thread has already seen lost and not
quarantined: the capability record shows it, and the destruction answers
"retained" for a window that the drain could have freed.

So the mark is made only from live, in one step, and its failure is the answer
that the loss came first. How long the gap is then no longer matters. RHI-D161
and RHI-D163 let a reading decide a present, where nothing is marked. Here the
mark itself decides. It takes no lock that a marker of a loss would have to wait
for, nor one that could give a result (RHI-D230).

### RHI-D290: The replay reads only what is the CPU's

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D73 or RHI-D284, or when a shader gets another way to write
memory.

RHI-D73 has the replay read no root that the GPU wrote, and RHI-D284 said which
writes count where their bytes are known. A dispatch whose root the GPU wrote may
write anywhere, and the replay followed the next root as if it had not. Three
rounds each found one such case, so RHV11 lists them all, by who can change the
bytes, when, and how the replay learns of it:

- _The CPU before the `submit`._ The bytes are there, and the copy has them. The
  replay knows that the CPU wrote them from the announcement. With host tracking a
  root that none covered holds bytes nobody vouches for, which RHC2 forbids to
  decide from, so it is not followed.
- _The CPU during the `submit`._ RHS4 orders it with nothing. One copy, made
  before the native call, keeps the pointer that is looked up and the count that a
  function returns from two different values. A program that observes the point
  and rewrites the root before the call returns meets a copy already made.
- _The CPU while the GPU works._ RHS4 forbids it for what a submission touches.
  The announcement is then the program's word that nothing in flight writes
  there, and the bytes are followed. Asking for an observation of every pending
  submission would end the traversal of every frame, in a program with several in
  flight and one pipeline that declares nothing.
- _The GPU by a known address,_ certain or possible: RHI-D284.
- _The GPU by an address the replay may not read._ The root is the GPU's, or the
  pipeline declares nothing, or it follows a pointer behind a pointer. The last
  could not be declared, and now can. Every mapped byte is then in doubt. RHP11
  and RHC2 leave no more: the access stays within a heap alive at the `submit`, or
  made before its outcome is known (RHI-D293).
- _A submission that is not replayed,_ or a write for which there was no room.
  The same.
- _A submission whose outcome is not known._ It counts as made. A function cannot
  be called later, on bytes that may have changed.
- _The GPU through a slot._ It writes textures, which lie where the CPU has no
  address (RHM6), and it writes no slot. An indirect record holds counts and no
  address, so its command writes what its pipeline declares.
- _Another thread that destroys the heap._ The lock orders it with the copy.

The doubt is no conflict. An access to every mapped byte would race with each
command of the program. What is lost is coverage, and it is reported where a root
is not followed. A program gets it back by writing its roots anew, which one with
a ring of them does each frame, and only with host tracking: without it nothing
tells the replay of the CPU's write.

### RHI-D291: A withdrawn window is told by the system

**State:** accepted (author, under the owner's delegation of 2027-01-02);
R9's, which is not cleared, and which calls have to end before the
acknowledgement is open there (RHI-D295) · **Revisit with** RHI-D287, or when
`sparkles:wsi` can end the calls of an application that does not answer.

RHI-D287 let a lost surface tell the program that its Android window was gone.
An activity sent to the background loses its window with no Vulkan call in
progress, and the next one may never come: the size is zero, the acquire is
`paused`, and a lease still held can be presented into a window that the system
has taken back. The other way round, Vulkan can report a lost surface, or a busy
window, while the native window stays. Neither stands for the other.

The system's rule is the
[callback's](https://developer.android.com/ndk/reference/struct/a-native-activity-callbacks):
drawing has stopped when it returns. Only the program can promise that, since its
frame may be on another thread. So it is told, closes its own calls, and says
when the last has returned. What `sparkles:wsi` takes for that today is that the
event was read, or that two seconds passed. The first says nothing of a frame in
progress, and the second nothing at all. A callback cannot wait for ever, so it
returns in the end without an answer. The program has then broken the system's
rule, and the reference keeps its calls from touching freed memory.

Nothing ends a lease by itself. A callback that did would end it under another
thread's recording, which RHI-D288 has the program order. The destruction does
it, and its cleanup may take longer than a callback has. Whether it may run
after the callback, when it still makes calls that touch the window, is open.

### RHI-D292: A claim is on the native window

**State:** accepted (author, under the owner's delegation of 2027-01-02); what
it says of Android is R9's, which is not cleared (RHI-D295) · **Revisit with**
RHI-D210 or RHI-D287.

A window has one presenter, and a claim that is parked or retained keeps others
out. `sparkles:wsi` names its window once for the process, and on Android gives
it a native window after another. A claim on that name, retained by a quarantined
device, would keep the application from ever drawing again, where RHW7 tells it
to present to a new window.

So the claim is on what a surface is made from, for as long as the system lends
it. An address will not do for that: once nothing holds the old native window, a
new one can have it. `sparkles:wsi` counts the arrivals and puts the number in the
handles. Should the system hand out an object again that an old swapchain still
uses, Vulkan answers that the window is in use (RHW1).

The claim exists to keep a second presenter out, and the window alive under
native objects that still name it. The surface does the second on Android by its
own [reference](https://docs.vulkan.org/refpages/latest/refpages/source/vkCreateAndroidSurfaceKHR.html).
Nobody can ask an activity to keep its window.

### RHI-D293: What can change before the acceptance

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHC2, RHI-D142 or RHI-D290.

RHV11 took the heaps live at a `submit` for all that an unknown write can reach.
RHC2 asks that a reached object be alive from the acceptance, and between the two
another thread may destroy a heap and make one at the same address. The bound was
too tight, and the program is right. A heap made in that window now begins in
doubt, and a rejection takes that back. The other way, to have every reached
object alive from the call on, would have taken a freedom from programs without
the debug mode to spare it a mark.

Between its replay and its acceptance this can change under a submission, and
each has its rule:

- _A heap it may reach by an unknown address_ is destroyed: legal, and its marks go
  with it (RHV3). _One is made:_ it begins in doubt (RHV11).
- _A heap or a texture it reaches by a known root or slot_ is destroyed. What is
  reached was decided by the bytes and slots at the call (RHC2), so the object is
  in use if the submission is accepted. The error waits for that (RHV4).
- _An object it names_ is destroyed, or a pool reset: in use until the call returns
  (RHG7), and an error at once (RHV4).
- _A texture is made_ over bytes that it accesses, and initialized: the entries are
  the heap's and not the texture's, and are checked (RHV3, RHM9).
- _A slot is rewritten, or memory written by the CPU:_ an error from the start of
  the call (RHC2). The library's own write of a slot, or an announced one, meets
  the entries of the replay, and the pair waits for the outcome (RHV9, RHV3).
- _Another submission is replayed:_ it finds the entries and those they would end,
  and reports what holds under the outcome (RHI-D142). It follows no root that the
  open one may write (RHV11).
- _A third is replayed after one of them is rejected:_ the writes of that one are
  gone, and no other's.
- _The point is seen reached:_ that makes the outcome known, accepted (RHV3). A
  root rewritten after that, before the call returns, meets a copy already made.
- _The device is lost:_ the outcome is still one of RHQ14's, and no later
  submission is replayed (RHQ6).
- _A lease ends:_ by this submission's own acceptance, or by a loss (RHW2).

### RHI-D294: The host's report rests on what is known

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHV9 or RHI-D290.

Without host tracking a submission that touches memory the CPU can map is told to
be incomplete, since nobody checks the CPU's side. Behind a pointer that the GPU
wrote, whether it does is not to be seen. Two runs with the same input to the
replay would owe different counts. So the report rests on what the replay knows:
that an access lies there, or that one it cannot place may. It errs towards
saying it, as incomplete coverage should.

It is one for the submission, and not the pipeline's. That one is said once and
then spent, while what the CPU does in the meantime differs at each submission.

### RHI-D295: Android is a slice of its own

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** R9's prototype has run.

Android takes a native window back, and its contract says that nothing touches the
window once the callback has returned. Which of Vulkan's calls do, whether a
callback can wait for all of them, and what happens when it cannot, is not in the
documents. Two rounds of review found the text wrong there, and more text would be a
guess. The task this specification answers is Linux with Vulkan and macOS with Metal.

So R5's scope is narrowed: RHW1 to RHW9 are about window systems where a native
window lives as long as the program keeps it, and Android's is RHW10, with oracle
34, RHI-D287, RHI-D291 and the Android part of RHI-D292. Its slice, R9, has a gate of
its own (RHI-D116). Android was not cleared. The verdict on R5 at `88024b0e6`
was given before any round had looked at a withdrawn window, and neither it
nor a later one on R5 is a verdict on Android.

Until R9 is built a presenter for an Android window is refused with `unsupported`.
RHW1 has that for a window the device cannot present to, and a program that can go on
without a presenter already handles it. `invalidArgument` would call a correct program
wrong. Nothing native is made and nothing is claimed, so the same window stays free for
whoever presents to it. That is the cost: `sparkles:ui-vulkan` keeps its own
presentation on Android until R9 is delivered, and with it what it needs of
`sparkles:vulkan-wsi` there.

### RHI-D296: A surface's loss goes with it

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D160 or RHI-D199.

A presenter learns that its surface is lost, and then its device is lost and it is
reattached. On Android, where a lost surface ends the presenter's use, two rules met
and two implementations answered the next acquire differently. That question is R9's.
On X11, Wayland and Win32 a rebuild makes a new surface and a reattachment does too,
after it has released the old one, so the answer followed from step 4 of RHW2's
acquire, which knows a loss only until the release. A flag kept on the presenter would
still have passed the page, so it is now said. Where the window itself is gone, making
the surface fails, as RHW1 says, and the program destroys the presenter.

### RHI-D297: A fault is asked only where it can show

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit when** the hazard corpus changes.

Oracle 19 asked each scenario of the corpus to lose its hazard with one declared
access. One scenario has two copies and no pipeline, and in three more the accesses
that conflict are a pass's, a copy's or an initialization's, which RHV10 enters
whatever a pipeline declares. So no tracker could pass it, or its author had to
guess which scenarios were meant. The oracle now names the access for each
scenario. Leaving out a read is preferred, and a write is left out only where the
other side is no declared read of another pipeline, since the declaration is then a
false promise about the program's writes (RHV2).

Oracle 4 had the same fault: it deleted every edge of a correct program and asked
for a report each time. The setup initializes textures that a scenario may not use,
and the last wait of three scenarios asks for a point already observed. Deleting such
an edge leaves the program correct, and a tracker that reported one would be wrong.
Where R3's other oracles say _each_, they list the members themselves, and no member
was found that the demand cannot be met for.

### RHI-D298: So does one on the writer's own queue

**State:** accepted (author, under the owner's delegation of 2027-01-02) ·
**Revisit with** RHI-D274 or RHB20.

RHI-D274 let a barrier on another queue show a write to the CPU once that queue has
waited for the writer. RHS3 left the writer's own queue to RHS1, which wants the
write's stage and kind named. So a wait that goes to another queue and back, or one
for the queue's own earlier point, showed less than the same wait made elsewhere.

Nothing in RHI-D274's argument asks for another queue. The semaphore's signal makes
all that the device wrote before it
[available](https://docs.vulkan.org/spec/latest/chapters/synchronization.html#synchronization-semaphores-signaling),
the wait comes before every stage of the submissions from there on, since the
backend waits in all of them, and a barrier from one of those stages chains with it
and makes what is available to the device available to the host. A barrier whose
effective stages hold none that the wait reaches, which are all but `host`, does
not chain with that wait, and one before it has only RHS1, as has the first by a
barrier that names `host`. RHI-D58's observation, which
orders no device work, is not such a wait.

On Metal the wait is a producer barrier of its own over every stage, with full
device visibility (RHB20), and the first barrier of each command buffer takes every
stage and the host (RHB12). The barrier to the host is that one or comes after it, so
the write, which an earlier submission made, is shown to the host in either case, and
the backend changes nothing. That it is so on an Apple GPU is untested, as is all
of RHB12.

## Open questions

Q1 and Q2 are decided (RHI-D7, RHI-D8), and Q8 (RHI-D119 to RHI-D125); the
numbering of the others is kept.

### Q3: An older-device tier

**Affects:** RHB3–RHB9, RHW5, RHM5. **Resolver:** the owner, after the
library has been iterated on (RHI-D2). **Blocks:** whether R6 also targets
Vulkan 1.1–1.3 devices, such as the Adreno 660, and MoltenVK.

The emulated path shows the API survives without descriptor heaps and
address commands on a Vulkan 1.4 driver. An older tier would also lose
buffer device address guarantees, timeline semaphores or swapchain present
fences on some targets, and each would need its own fallback.

### Q4: A validation layer of our own

**Affects:** RHV1–RHV11. **Resolver:** the owner. **Blocks:** nothing before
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

**Affects:** RHM1, RHQ6, RHQ12, RHB17. **Resolver:** the owner, with `sparkles:image`.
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
global barrier took 4.77 ms on RADV; with no barrier at all it took
2.63 ms, which is a bound, not a competitor, since that run is incorrect.
A split barrier, signalled after A and waited before C (a `VkEvent` pair),
took 4.56 ms; moving B to a second queue joined by a timeline took 3.05 ms.
The model already has queues and timelines, so the question is whether a
split barrier earns a place in the API on any GPU, which needs a measurement
on hardware other than RDNA 4 and on Metal, with matched work and output
checks. Until then the figures speak for that workload on that GPU only.

### Q8: Presenting on Metal 4

**Resolved** by RHI-D119 to RHI-D125, from prototype P9
([results](../../research/rhi/experiments/p9-metal-present/README.md)): the
contract of RHW1–RHW9 holds, with a part of its own for Metal. What P9 could
not show on a locked session gates only the macOS default (RHI-D125). The
heading stays for the links to it.

### Q9: Present mode and pacing

**Affects:** RHW2, RHW6, RHW8, RHI-D46, RHI-D52, RHI-D54, RHI-D55,
RHI-D61, RHI-D66, RHI-D76, RHI-D124, RHI-D125, RHI-D134. **Resolver:** the
owner.
**Blocks:** nothing before R5.

FIFO stalled after 7–11 presents on Weston with both lavapipe and RADV,
because the compositor stopped sending frame callbacks, while mailbox ran
every frame. Whether that is Weston's behaviour or the presenter's, which
mode a painter should default to, and whether present wait or frame
callbacks should pace it, need a run on a real compositor session.

### Q10: Barrier chains with no work between

**Affects:** RHS1, RHV3, RHB12, RHI-D56, RHI-D77, RHI-D84. **Resolver:** the owner,
by asking Khronos. **Blocks:** nothing; RHS1 rests on the validation
result until it is answered.

RHS1 chains two barriers when their widened execution scopes intersect,
and Khronos' synchronization validation orders such a chain, clean on the
trace on all three owned devices (RHI-D56). Vulkan's current text, though,
forms a chain when the operations in the first barrier's second scope and
those in the second barrier's first scope intersect: sets of operations,
which, read literally, share only work recorded between the two barriers,
so that with no work between them the text could be read like Apple's
rule. No text found says whether a chain needs that work. The
question for Khronos is whether two barriers with no command between them
chain through a shared stage; if they do not, RHS1, the tracker and the
hazard corpus's chain fixtures change. A validation-layer or driver probe
with no work between the barriers would be evidence short of an answer.

### Q11: Waiting from a fiber

**Affects:** RHG2, RHG3, RHQ4, RHQ6, RHQ10, RHQ11, RHQ12, RHQ16, RHW6,
RHI-D89, RHI-D90, RHI-D96, RHI-D97, RHI-D120. **Resolver:** the owner.
**Blocks:** nothing before R2.

`waitTimeline` and `waitIdle` block the calling thread in a native wait.
Called from a fiber on an event loop of `sparkles:event-horizon`, they
block the loop's thread and every fiber on it. Waits for the library's
locks do the same, since every call that may take one pins its caller
(RHI-D90). `sparkles.base.sync`'s primitives, unpinned, park a fiber
through its parker instead, so the loop keeps running. The question is
whether the RHI's native waits and lock waits should do the same, decided
for both together, with what one call at a time (RHG3, RHW6) and RHQ16's
wait for a call to leave then mean for a suspended fiber, and then which
thread makes the native wait and wakes the fiber: a thread of the
library's own, the loop's blocking pool, or a native wait the loop
can poll, such as a semaphore exported as a file descriptor.
