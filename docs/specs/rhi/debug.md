---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Debug mode

## Introduction

The Khronos validation layers check a Vulkan program's synchronization by
tracking resources: which buffer or image each command touches. This API
has almost none to track. Shaders reach memory through pointers in their
root, and copies, index binds and indirect arguments go through
device-address commands, which the synchronization validation layer does not
see either. A program in this model can therefore run clean under every
layer and still race. Tested hardware is no better judge: RADV forgives
weakened barriers, and lavapipe runs one command at a time.

The library's answer is a debug mode inside the RHI. It knows what the
layers do not: the address ranges each command touches, the barriers and
timeline waits between them, and, from each pipeline's declaration, what
each shader reads and writes through its root. Checking the program against
the contract then becomes a replay of each submission over address ranges.
Whether a Vulkan validation layer of the project's own would add anything is
[open question Q4](./decisions.md#q4-a-validation-layer-of-our-own).

What the debug mode cannot know, it must not pretend to. A shader that picks
a pointer from data the GPU wrote, or a CPU store into mapped memory that no
call announced, leaves no trace in what the library sees; two programs, one
racing and one not, can present it the same events. Its promise is
therefore exact over the events it is given, and it says where its view is
incomplete instead of reporting a program safe.

## 1. The tracker

**RHV1: Enabling.** The debug mode **must** be selectable per device at
creation and **must not** change any result a correct program observes when
selected, timing excepted. When it is not selected, recording a draw
**must** cost no more than 2 % over a build without the debug mode,
measured as the median CPU time per draw of the per-draw benchmark
(100 000 draws, median of 5 rounds of 15 runs) on the same machine.

**RHV2: Declared accesses.** A pipeline **must** be able to declare, for each
pointer and each descriptor-slot index in its root, the shader stages that
read or write through it and which of the two each does, over how many
bytes or slots, and, for a slot, whether it is sampled or used as storage;
and to mark a declaration _conservative_, a superset of what the shader may
touch, its stages included; and to say that its shaders _write elsewhere_,
through an address that its root does not hold, such as one read from behind a
pointer. A pipeline that reads a root **must** also
declare the byte ranges of the root struct it reads directly and the
stages that read each, and every draw or dispatch with it, but for an empty
one ([RHG1](./SPEC.md#_4-requirements-that-span-the-topics)), which
contributes nothing at all, **must** contribute those ranges of its root as
`shaderRead` in those stages. A
pipeline with no declaration, one that writes elsewhere, or one whose root is
written by the GPU, **must** contribute _incomplete coverage_
(RHV8), reported once per pipeline, never an empty access set; for a root the
GPU wrote, that
coverage is for what the command reaches through the root, while its
direct reads of the declared root ranges stay exact. A root counts as the
GPU's unless RHV11 says that it is the CPU's. Where a declaration gives
its bytes or slots by a function of the program's, that function **must** read
nothing but the declared ranges of the root it is given, and is bound like the
diagnostic callback ([RHG2](./SPEC.md#_4-requirements-that-span-the-topics)).
The replay calls it with the bytes captured for the submission (RHV3), never
for a root the GPU wrote, and never under the debug mode's lock
([RHI-D281](./decisions.md#rhi-d281-the-debug-mode-s-lock-pins-only-while-held)).
A declaration is trusted as given: a field of a declared root that the
declaration leaves out is not tracked, and an access through it is outside the
debug mode's view. So who declares anything of a pipeline vouches for every
write of memory that its shaders may make, and **must** say that it writes
elsewhere where it cannot: after a write that no declaration mentions, the
replay may read bytes of a later root that the GPU is writing (RHV11).

_Rationale:_ The tracker can only be as sound as the declarations. Typed
GPU pointers in D roots can derive them; where no typed root exists, the
declarations are the program's. A barrier makes a write visible only to the
stages it names (RHS1) while one root serves every stage of a PSO, so a
declaration without stages either misses a fragment read after a barrier
to the vertex stage or convicts the legal twin whose vertex shader reads;
an independent review's model on 2026-12-20 did both. A read alone does not
tell sampling from a read-only storage access, which RHD8 types apart.
Without the root's own ranges, a CPU overwrite of a root in flight and an
omitted shader destination after a dispatch that wrote the root go
unreported (RHI-D59).

**RHV3: Replay at submission.** At each submission, but for one whose
suspended passes break RHC5's chain, the debug mode **must** replay its
command buffers over the accesses they make — the ranges of
their commands, the declared shader accesses, and the host accesses
announced (RHV9) — keyed by device, heap and placement, with a texture's
[subresources](./commands.md#_2-synchronization) tracked apart. It **must**
apply the dependency rules of
[RHS1, RHS2 and RHS5](./commands.md#_2-synchronization) as stated: on one
queue,
carrying its earlier submissions' accesses forward so that a barrier of a
later submission orders them; across queues, carrying each submission's
predecessors only along the waits it and earlier submissions to its queue
made, a wait for (T, v) bringing every submission it covers — every
submission that signalled T up to v, every earlier submission to that
queue whatever timeline it signalled, and their predecessors — and
ordering them, with all their writes visible, before every access of its
own submission and of every later one to its queue, in every stage. A
barrier's stages and access kinds are its effective ones
([commands section 3](./commands.md#_3-stages-and-access-kinds)), those
its device and its command buffer's queue offer, computed as the backend
computes them. An observation
([RHQ4](./submission.md#_1-queues-and-submissions)) orders no device access
and serves only the host-access check of RHV9. Before the native call, the
replay **must** capture the host-known inputs of
[RHC2](./commands.md#_1-recording), the slots and the host-written root
bytes a submission reaches, and, for data the GPU produces, only its
address, declared spans, stages and provenance, never reading that data on
the CPU nor scanning the memory it reaches. It **must** also enter the
submission's effects into its history before the native call, so that a
submission another thread makes after observing the point finds them, and
withdraw them if the submission is rejected. Of a submission it does not
replay, the effects are its initializations alone, without their writes
(RHC5), and what RHV11 says of root bytes, entered and withdrawn in the same
way, and a report that depends on
them waits for the outcome like the pairs below. Until the outcome is known
([RHQ14](./submission.md#_1-queues-and-submissions)), every entry those
effects would subsume **must** stay in the history beside them, and another
submission's replay made meanwhile **must** find both. A pair it finds that
holds under only one outcome, with one of those effects or with an entry they
would subsume, **must** be reported once the outcome is known, and then only
if it holds. A point seen reached makes the outcome known: accepted
([RHI-D142](./decisions.md#rhi-d142-history-waits-for-the-outcome)). It
**must** report every
conflicting pair that neither a chain of barriers and waits nor RHS2's
dependency within a pass orders, grouped into one
diagnostic per pair of commands, but for a pair whose earlier access was
subsumed, as defined below, before the later one was replayed: the access that
subsumed it conflicts with the later one over the same bytes, and that pair is
reported and stands for it
([RHI-D135](./decisions.md#rhi-d135-a-subsumed-access-needs-no-report)). It
**must** also check
the aliasing rule of [RHM9](./memory.md#_2-texture-heaps-and-placement).
The history of a range belongs to its heap's bytes. Destroying a texture
**must** drop its handle and what is tracked per subresource, its
initialization included, and **must** keep its accesses and their orderings,
as accesses to the bytes of its placement, so that a texture placed there
later is checked against them. An entry **must** stay until it is _subsumed_ —
a later write over all its bytes, exact (RHV8) and of a submission not
rejected, is ordered after it with its own write, if it is one, visible to
that write, so that whatever is ordered after the later write is ordered after
the entry too, or a later read does, as below — or until the heap is
destroyed, which
**must** drop every entry of it. One write has to do so alone, and of an entry
over several subresources for all of them. Only a write that RHV10 calls
_whole_ does, and an access through another
texture over the same bytes is subsumed only by an access of every subresource
([RHI-D275](./decisions.md#rhi-d275-only-a-whole-write-subsumes)). A read of a
submission not rejected subsumes an earlier command's read on the same queue
where it reads all that the entry does in the same stage and neither is an
attachment access; a conservative one only does where the entry is
conservative too, and one with gaps (RHC7) where the entry is over the same
bytes. Nothing need
order the two: a barrier, a wait or an observation that orders something after
the later read orders it after the earlier one, and a write needs no read made
visible to it (RHS1)
([RHI-D282](./decisions.md#rhi-d282-a-read-ends-an-earlier-read)). An access
**must not** subsume an entry before every access of its command has been
checked against it, and an attachment access none before every access of its
render pass has, all segments included: RHS2 orders them among themselves, and
nothing outside the pass through them. So the operation that begins a pass
subsumes nothing, and the one that ends it does
([RHI-D278](./decisions.md#rhi-d278-a-pass-ends-what-came-before-it-as-it-ends)).
A long
streaming run that does neither may
exhaust the debug capacity, which RHV8 reports as incomplete coverage.

A lease's image lies in no heap of the library's. When an acquire grants a
lease, the tracker **must** enter its texture as initialized and with no
access: the accesses of an earlier lease of the same image are the presenter's
to order ([RHW2](./presentation.md#requirements)), and no later access is
checked against them. Accesses within the lease are kept and checked like any
others, and its handles by the lease's serial (RHV4).

_Rationale:_ A program that reuses a destroyed texture's bytes still owes its
last accesses a barrier or a wait (RHM9). Dropping them with the texture would
remove the only trace of that mistake
([RHI-D107](./decisions.md#rhi-d107-debug-history-belongs-to-the-heap-s-bytes)).

**RHV10: What each command accesses.** The replay **must** enter these
accesses and no others, one entry for each access, or for each of the several
that a row names, and for each stage of it; an access is exact unless its row
says otherwise, and a write is _whole_, leaving none of what it writes as it
was, only where its row says so
([RHI-D283](./decisions.md#rhi-d283-one-list-of-accesses)). The size of an
entry decides what subsumes it, and never how many reports a pair of commands
gets, which is one (RHV3): a hazard if any conflict of the pair is exact, not
counting one that is ordered or whose earlier access was subsumed:

| Command                                                    | Access and stage                                           | What it touches                                                                                  | Whole                                                    |
| ---------------------------------------------------------- | ---------------------------------------------------------- | ------------------------------------------------------------------------------------------------ | -------------------------------------------------------- |
| `copyMemory`                                               | `transferRead`, `transferWrite`; `transfer`                | the source range; the destination range                                                          | yes                                                      |
| `copyMemoryToTexture`                                      | `transferRead`; `transfer`                                 | the bytes of the region's rows ([RHC7](./commands.md#_1-recording))                              |                                                          |
|                                                            | `transferWrite`; `transfer`                                | the region's mip level, in each of its array layers, as one                                      | if the region is all texels of the level, all its depths |
| `copyTextureToMemory`                                      | `transferRead`; `transfer`                                 | the region's level and layers, as one                                                            |                                                          |
|                                                            | `transferWrite`; `transfer`                                | the bytes of the region's rows (RHC7), as one                                                    | if no gap lies between them                              |
| `copyTexture`, `blitTexture`                               | `transferRead`, `transferWrite`; `transfer`                | each region's level and layers, as one                                                           | as for `copyMemoryToTexture`                             |
| `initializeTexture`                                        | `transferWrite`; `transfer`                                | every subresource, as one ([RHM8](./memory.md#_2-texture-heaps-and-placement))                   | yes                                                      |
| `beginRenderPass`, unless it resumes                       | as [RHC3](./commands.md#_1-recording) says                 | each attachment; a depth-stencil one that loads one aspect and not the other is read and written | no                                                       |
| a draw, of its attachments                                 | as RHC3 says                                               | each attachment                                                                                  | no                                                       |
| `endRenderPass`, unless it suspends                        | as RHC3 says                                               | each attachment                                                                                  | yes                                                      |
| `drawIndexed`                                              | `indexRead`; `indexInput`                                  | the indices that it takes, from its first on                                                     |                                                          |
| `drawIndexedIndirect`                                      | `indexRead`; `indexInput`                                  | all of its index range ([RHC6](./commands.md#_1-recording))                                      |                                                          |
| every indirect command                                     | `indirectRead`; `indirect`                                 | the bytes of its records (RHC6), as one if none lie between them, else one for each record       |                                                          |
| a draw or a dispatch whose PSO reads a root                | `shaderRead`; the stages declared                          | each declared range of the root (RHV2), also of a root the GPU wrote                             |                                                          |
| what it reaches by a declared pointer, unless null         | `shaderRead`, `shaderWrite`; the stages declared           | the bytes declared, from the address on; exact unless declared conservatively                    | if exact                                                 |
| what it reaches by a declared slot index                   | `descriptorRead`; the stages declared                      | the slots declared, as one; exact in the same way                                                |                                                          |
|                                                            | `shaderRead`, `shaderWrite`; the stages declared           | the subresources of the view in each slot of textures; exact in the same way                     | if exact                                                 |
| a barrier, a setter, a bind, a timestamp, an empty command | none                                                       |                                                                                                  |                                                          |
| a CPU read or write announced (RHV9)                       | a read, which needs `hostRead` (RHS3), or a write; the CPU | the bytes announced                                                                              | no entry                                                 |
| a write of a descriptor slot, a copy of slots              | a write; the CPU                                           | the slots written; a copy's sources are not checked                                              | no entry                                                 |

Every read is subject to RHV3's rule for reads. The accesses of a command are
checked together and none of them against another (section 2 of
[commands](./commands.md#_2-synchronization)), but for a shader's write over
its own arguments (RHV4). A command with an argument in error contributes the
report and its other accesses. A declared pointer that starts in a live heap
and runs past its end contributes the part within that heap, as its
declaration has it, exact or conservative. Any other range or pointer that
RHV4 reports contributes none, and a slot it reports its `descriptorRead`, if
it is within a heap that is set, and nothing through it. A texture that is not
initialized
or was replaced contributes its accesses all the same.

**RHV11: What the replay reads, and when it may.** Of the program's memory the
replay **must** read nothing but, for a draw or a dispatch that is not empty and
whose PSO reads a root, the bytes of that root that its declaration names: the
ranges the shaders read, the pointers and the slot indices. It never reads an
index, an indirect record, a copy's source or what lies behind a pointer. It
**must** read those bytes only if every one of them is _the CPU's_ as that
command's turn comes, and then once, before the native call and under the debug
mode's lock, into a copy from which all else about the command follows and which
is all that a function of RHV2 is given. Otherwise it reads none of them, calls
no function and follows nothing of the root (RHV2)
([RHI-D290](./decisions.md#rhi-d290-the-replay-reads-only-what-is-the-cpu-s)).

A byte is the CPU's if it lies in a live heap that the CPU can address, no write
of the GPU's has come to it since the CPU last wrote it, and, with host tracking
(RHV9), an announced write has covered it since the heap was made. Without host
tracking no CPU write is known, so every byte is the CPU's from the heap's
creation to the GPU's first write, and never again after. The GPU's writes are
these, each from its command's turn on, after that command's own root was
judged, for every command replayed later, on any queue and ordered or not:

| What writes                                                                                                                                                                                                                    | The bytes that are no longer the CPU's                     |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------- |
| `copyMemory`, `copyTextureToMemory`: the call gives the address                                                                                                                                                                | those that RHV10 enters                                    |
| a draw or a dispatch, direct or indirect, through a pointer declared to be written, in a root that is the CPU's                                                                                                                | those that RHV10 enters, of a conservative declaration too |
| the same, where that root is not the CPU's                                                                                                                                                                                     | every mapped one                                           |
| a draw or a dispatch whose PSO reads a root and has no declaration, or writes elsewhere (RHV2)                                                                                                                                 | every mapped one                                           |
| a submission that is not replayed (RHC5)                                                                                                                                                                                       | every mapped one                                           |
| a write that the tracker has no room to keep (RHV8)                                                                                                                                                                            | every mapped one                                           |
| an attachment, a texture through any slot, the GPU's choice too, a copy or a blit to a texture, `initializeTexture`, a timestamp, a declaration that only reads, a PSO that reads no root, an empty command, a command dropped | none                                                       |

_Every mapped one_ is every byte of every heap of the device that the CPU can
address and that is live at that `submit`, or is made while the submission's
outcome is unknown: an object reached has to be alive only from the acceptance
on ([RHC2](./commands.md#_1-recording)). A heap made then begins with every
byte in that doubt, and with what the other rows of the same submission write
at its addresses, which may have been another heap's until then. One made
after the outcome is known begins as said above. An implementation that proves
a tighter bound **may** use it: a write of no bytes, a write without room
known to be a texture's, or a submission not replayed in which nothing can
write a buffer, leaves every byte as it was. The doubt is no access: it enters
nothing into the history, conflicts with nothing and gives no report of its
own
([RHI-D293](./decisions.md#rhi-d293-what-can-change-before-the-acceptance)).

A write stands while its submission's outcome is unknown, so a root is not
followed then even if that submission is rejected later. A rejection **must**
take its writes back, for what is replayed after it and from the heaps made
meanwhile, and leave the CPU's as they are. An announced CPU write **must**
make the bytes it covers, and no
others, the CPU's again, whatever is still pending: by
[RHS4](./commands.md#_2-synchronization) no submission in flight may touch them,
and one known to is a conflict that RHV9 reports. An observation or a barrier to
the host makes no byte the CPU's.

Slots are judged by what the library itself keeps of each, under the same lock:
only its own calls write one, on the CPU, and the GPU never does. Destroying a
heap **must** take it from the tracker under that lock before its native release,
so that a root in it is read whole or not at all. A CPU write, of memory or of
a slot, that is not ordered with a `submit` which may read it is a programmer
error from the start of that call (RHC2), and nothing is promised of what the
replay then finds there.

**RHV8: Kinds of report.** Every report **must** be either an _API
error_, a programmer error of RHV4 that is not a conflict, or one of three
synchronization reports: a _hazard_, a conflict between accesses that are exact; a _possible hazard_,
a conflict, or a programmer error of RHV4 that only a conservative
declaration implies; or _incomplete
coverage_, naming the pipeline, the host accesses left unannounced without host
tracking (RHV9) or the exhausted debug capacity that left part of a submission unseen. A
submission with incomplete coverage **must never** be reported as free of
hazards.

**RHV9: Host accesses.** Host tracking **must** be selectable per device
with the debug mode. With it selected, the program promises to announce
each CPU read or write of mapped memory, by range, and the debug mode
**must** check every announced access against accepted submissions
([RHS3, RHS4](./commands.md#_2-synchronization)); an unannounced access is a
programmer error outside its view. An announcement and the access it tells of
**must** lie on the same side of every `submit` that they could matter to: one
made after a newer submission for an older write would give back bytes that
the GPU has written since. Without host tracking, each replayed submission
that may touch memory the CPU can map **must** get one incomplete-coverage
report, the _host's_, beside those of its pipelines and however often these
were used before. It may where an access that the replay enters lies in such
memory, and where one that the replay cannot place is of a buffer, while a
heap the CPU can address is live at the `submit`: a draw or a dispatch, not
empty, whose PSO reads a root and has no declaration, or writes elsewhere, or
declares a pointer in a root that is not the CPU's (RHV11). What a slot
reaches is a texture and no such access. A heap made while the outcome is
unknown shares RHV11's doubt and asks for no such report. The report says that
the submission
may have touched it, and enters nothing into the history
([RHI-D294](./decisions.md#rhi-d294-the-host-s-report-rests-on-what-is-known)).
The
debug mode **must** treat an observation of a point (RHQ4) as known to
every host thread; handing it from one thread to another is the program's.
An observation orders host accesses only: a later submission's conflicting
access is checked by RHV3 alone. A CPU write or copy into a descriptor slot is
a call of the library's, checked in the same way with host tracking or without
([RHD4](./descriptors.md#requirements)). An announced write makes its bytes
the CPU's again where the GPU had written them (RHV11). Each pair of a CPU
access and a
command that conflict and that nothing orders is one hazard, or one possible
hazard where the command's access is only declared conservatively, and no API
error (RHV8,
[RHI-D277](./decisions.md#rhi-d277-a-cpu-access-too-early-is-a-hazard)).
The corpora (RHV5) and the traces of [oracle 23](./testing.md#_3-oracles) run
with host tracking selected.

_Rationale:_ A word written and restored between two library calls while a
reader is pending leaves every snapshot the library could take unchanged.

## 2. What the debug mode checks

**RHV4: Programmer errors.** Besides hazards, the debug mode **must**
report: a barrier inside a render pass (RHS2), or a command recorded where
RHC10 forbids it or after its buffer's `end`, a second `end`, an `end` with a
render pass open (RHC10), and a `submit` to a queue the device has not, with a
timeline of another device, or of a buffer of another device or queue, not
ended, named twice or accepted
already, but for an overflow buffer's state (RHG1, RHC11); a null handle that
a command or a `submit` names, but for a pass's attachment, which is RHC3's;
objects of another device that one call names,
one error however many, unless `submit` refuses them for it or an ended lease
comes first (RHG1, RHW2); a draw or dispatch with no PSO ever bound in its
command
buffer, a dispatch after a render pass with no `bindPso` since, and a draw
in a render pass that relies on a PSO bound before that pass began, a
`drawMesh` with a vertex PSO bound, on a device with mesh shading, and any other
draw with a mesh PSO bound, and a draw whose PSO has other targets than the pass
(RHC4); a render pass that RHC3 refuses, one error however many of its rules
it breaks, beside the one for its place; a submission whose suspended passes
break RHC5's chain, one error for the submission; a GPU range that lies in no
live heap of the device or spans two (RHM4), is off its argument's alignment,
or is too short for the indices of a direct draw or the records of an indirect
command, of which an empty one needs none (RHC6), one error a range; an
indirect stride RHC6 does not allow, a count of
records past its limit, and a count or a number of a direct command past
RHC6's limits, but never what an indirect record holds; a texture copied or
blitted from or to without
the usage for it, overlapping memory ranges of a copy or ranges of unequal
size, a memory
offset off its multiple, a copy
row pitch that is not a whole number of texel blocks, is shorter than a row of
the region or exceeds 2^31 − 1 bytes, a slice pitch that is not a whole
multiple of the row pitch or is shorter than a slice of the region's rows, a
pitch that does not narrow to 32 bits, and a copy whose last byte lies past
its memory range (RHC7); a copy or a blit whose formats, aspects or filter the
profile does not pair; one whose regions or texture types it does not allow,
one error however many of its rules they break: a region that leaves its mip
level or its texture's slices, is empty or breaks the granule, two that differ
in the number of their slices or, for a texture copy, in extent, a 3D texture
with one that is not, two regions of a copy that share a texel, and two of a
blit that share a subresource (RHG10, RHG11); a viewport or a scissor outside
RHG13's ranges; a timestamp at `host`,
at no stage, at several, or at one its device or its command buffer's queue does not offer,
or inside a render pass at a stage other than the vertex and fragment stages,
a stage being one error however many of these rules it breaks, a second
timestamp in one slot of a recording, or one in a slot its pool lacks (RHC8);
through an exact declaration, a pointer whose declared bytes lie in no live
heap of the device or span two (RHP11), one error a pointer however many
stages read or write through it, a null one or one of no bytes reaching
nothing ([RHI-D276](./decisions.md#rhi-d276-a-declared-pointer-into-no-heap)),
a slot read with no heap of its kind set, a
descriptor index at or past its heap's capacity, a slot
never written, a slot a destroyed texture invalidated (RHD7, RHD8), or a
use of a slot that does not match the
kind of its last write (RHD8); a texture that a command or an exact
declaration uses
before its `initializeTexture`, a lease's texture excepted (RHW2), at the
first such use: a shader read or write,
a copy or a blit from it or to it, whole or partial, and a render pass that
attaches it, whether it loads, clears or discards (RHM8), a use in a
submission that is not replayed (RHC5) being none; the use of a replaced
texture (RHM9), its own initialization, a command that names it or its view
and a shader's access through a slot that it invalidated (RHD8) alike, one
error for the texture, at the first use that an exact access or a command
makes, and at most one possible hazard before it, at the first use that only a
conservative declaration makes, both apart from what a missing initialization
of the same texture gave before, a use in a submission that is not replayed
being none here too; on a live device, an
object destroyed, a command pool included, or a command pool reset, while one
of these still uses it: a recorded command buffer not yet discarded, but for
the pool it came from and for the handles of an ended lease (RHW2), a
submission accepted and not observed complete, or a `submit` that names it and
has not returned, whether or not its point was observed, or one that only
reaches it by what was replayed (RHC2) and whose outcome is unknown, reported
once it is accepted; or, for a timeline, a thread waiting for it, a release a
retire
queue holds at one of its points, or a presenter that keeps it; a timeline
named only by a wait is named like any other, and the error is one report
however many of them hold (RHC1, RHG4, RHG7, RHQ16); an
object destroyed before an object made
from it, on a live and on a lost device (RHG4); for a PSO that reads a root,
one that is null, misaligned or in no live heap of the device, or whose
declared bytes run past its heap's end, one error a root (RHP11);
a shader write an exact declaration places over the index data or
indirect arguments of its own command (commands section 2), the same with a
conservative declaration being a possible hazard (RHV8); a barrier naming on a
side an access kind valid in none of the stages it names there, whether or not
the queue offers them (RHS1);
a point of a `submit` that breaks RHQ3, one error for each such point, its
completion and each wait, however many of these rules it breaks: a signal of
another queue's timeline, one of a value that does not increase or passes 2^63
− 1, a wait for a value above every one that an accepted submission signals
and that the counter has reached, and a signal or a wait farther than
`maxTimelineStep` from the timeline's current value, from a value that an
accepted submission which has not completed signals or waits for, satisfied or
not, or from another
point of the same `submit`, where both are in error; on a live device, a
handle of an
ended lease recorded,
or submitted in a command buffer recorded before the lease ended, one report
at that `submit`, after the thread check and the loss and before every other
check, none of which is made of a command that names such a handle or enters a
recording already poisoned or one whose lease has ended, while any other
command that poisons a recording is checked in full (RHW2, RHC11); a live
lease's handle in a command buffer given to a `submit`, or to the present of
another lease, one report at that call (RHW2); a lease presented or discarded
that was never granted, after its end, or to another presenter than its own
(RHW2); a
presenter call from a thread other than its connection's owner thread (RHW6);
a presenter reattached while its device is live (RHW7); a presenter created
for a window that still has a presenter,
attached, detached, parked or retained (RHW1); a drained device destroyed
while presenter state, a claim on a window included, is still parked with it,
or a lost device destroyed, drained or not, while a presenter
is still attached to it (RHW7); a quiesced
operation — waiting for the device to idle, releasing parked presenter
state or destroying the device — called while another call on the device,
a recording call included, is in progress, a command buffer merely left
open not counting (RHG3); and a release that calls its
own retire queue (RHQ10).

**RHV5: Corpus acceptance.** On the [hazard
corpus](../../glossary.md#hazard-corpus), the debug mode **must** report, for
every broken variant, at least one report of the kind the variant records, at
the command it records, and no API error, hazard or possible hazard of another
kind: a hazard for a missing or weakened barrier or wait, and an API error for
a missing initialization, which leaves no conflicting pair
([RHI-D108](./decisions.md#rhi-d108-a-missing-initialization-is-an-api-error)).
It **must** be _clean_ on every correct one: no API error, hazard or possible
hazard, and exactly the
incomplete-coverage reports the scenario's recorded expected coverage
lists. On a programmer-error corpus — one program per error RHV4 lists, each
with a correct twin that differs only in that error — it **must** report
each error in one diagnostic, at the offending command, and be clean on the
twins. No broken variant and no program with a programmer error **may** run on
a driver: each goes through the library's real recording, tracker and
submission, up to the hook that captures the native call
([RHQ9](./submission.md#_2-device-loss),
[RHI-D127](./decisions.md#rhi-d127-a-broken-variant-never-runs-on-a-driver)).
Each run **must** record, per driver and scenario, whether the correct variant
ran, was skipped, or could not run there, and that each broken one was
captured.

## 3. The validation layers

**RHV6: Clean under the layers.** The library's tests, and each painter's
acceptance runs, **must** report no message other than a tool's notices about
its own settings, under each path's validation:

| Path            | Validation                                                                                        |
| --------------- | ------------------------------------------------------------------------------------------------- |
| Vulkan heap     | Khronos validation layer with synchronization and GPU-assisted validation                         |
| Vulkan emulated | the same, on each driver whose GPU-assisted shaders compile; synchronization validation otherwise |
| Metal           | Metal API validation and Metal shader validation                                                  |

A clean run is necessary, not sufficient: none of these tools sees hazards
through GPU pointers.

_Rationale:_ GPU-assisted validation fails to compile its instrumented
shaders through MoltenVK's SPIR-V translation, and Metal's validation was
never shown to notice a missing barrier.

**RHV7: The validation twin.** For testing only, the Vulkan backend **may**
lower its address commands to classic buffer commands, so that
synchronization validation sees hazards between two commands. The twin
**must not** be the default and **must not** change results.
