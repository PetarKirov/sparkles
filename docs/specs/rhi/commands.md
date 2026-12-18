---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Commands and synchronization

## Introduction

A command buffer records draws, dispatches, copies, render passes, barriers
and timestamps, and a submission hands it to a queue. Recording is where a
program spends its CPU time, and the model keeps it cheap: a draw is a PSO
already bound, a root pointer and a count. The rules that matter are those
about state that does not survive a boundary — a render pass, a native
encoder — because the backends disagree there unless the contract decides.

Synchronization has two tools. Within a queue, a barrier orders every prior
command in its source scope against every later command in its destination
scope; it names no resource. Between submissions and with the CPU, timeline
points order work ([submission](./submission.md)). Images stay in one
general layout, so neither tool ever changes a layout. The second half of
this page states the rules, and the [hazard
corpus](../../glossary.md#hazard-corpus)
is their acceptance suite.

## 1. Recording

**RHC1: Pools and command buffers.** A command buffer **must** be recorded
from a command pool by one thread at a time ([RHG3](./SPEC.md#_4-requirements-that-span-the-topics)).
A command buffer **must** be submitted at most once. The memory a pool uses
for recorded commands **must** be reused only after every submission of its
command buffers has completed.

**RHC2: Root lifetime.** The root data a draw or dispatch points at, and
everything reachable from it, **must** stay unchanged from recording until
the submission's completion point is reached, unless the program
synchronizes the change with a barrier on the GPU.

**RHC3: Render passes.** `beginRenderPass` **must** take at least one
attachment and at most eight colour attachments, and **must** set the
viewport and scissor to the whole render area and the depth-stencil state to
its default. `setViewport`, `setScissor` and `setDepthStencil` **must** have
no effect outside a render pass.

**RHC4: PSO binding across a render pass.** A render pass boundary **must**
end the current PSO selection. A draw or dispatch **must** be preceded by a
`bindPso` recorded in the same command buffer, and a dispatch after a render
pass by one recorded after that pass. A draw or dispatch without such a
binding is a programmer error on every backend, which the debug mode
**must** report.

_Rationale:_ On Metal a render pass ends the compute encoder and its
bindings; the Vulkan backends keep them. Stating the rule for every backend
makes a program that relies on Vulkan's behaviour wrong everywhere, and the
debug mode finds it on any backend instead of a crash on Metal. A dispatch
with no PSO ever bound crashed lavapipe outright.

**RHC5: Suspended render passes.** The segments of one suspended and resumed
render pass **must** be submitted together, in one submission, in recording
order.

**RHC6: Addresses in commands.** Indexed draws **must** take their indices,
and indirect draws and dispatches their arguments, as GPU ranges. A range
**must** satisfy [RHM4](./memory.md#_1-gpu-heaps) and the alignment of its
argument type.

**RHC7: Copies.** The command set **must** include copies from memory to
memory, from memory to a texture region and from a texture region to memory,
each with byte offsets and pitches, and a copy and a scaled blit from one
texture region to another, with nearest or linear filtering. A texture
region's offset and extent **must** be multiples of the copy granularity,
except at a mip level's edge.

_Rationale:_ Effects read scratch targets as textures, and text-lab's loupe
scales a region of the frame; without a texture copy each costs a round trip
through memory.

**RHC8: Timestamps.** `writeTimestamp` **must** write a GPU time, in ticks of
the capability's timestamp period, no earlier than the completion of the
selected stage of all prior commands. Inside a render pass only the vertex
and fragment stages **may** be selected. A timestamp the driver did not
write, or wrote as zero, **must** read back as absent, never as a time.

**RHC9: Timestamp precision.** The capability record **must** report, per
path, one of two precision classes for timestamps outside and inside render
passes, and a program **must not** compare times across classes:

| Path            | Outside a render pass                              | Inside a render pass                                       |
| --------------- | -------------------------------------------------- | ---------------------------------------------------------- |
| Vulkan heap     | _stage_: at the selected stage                     | _stage_                                                    |
| Vulkan emulated | _stage_                                            | _stage_; KosmicKrisp writes zero for most entries (absent) |
| Metal           | _boundary_: a command-buffer marker, with no stage | _stage_, vertex or fragment only; some entries unwritten   |

_Rationale:_ Metal records stageless markers outside render passes, so its
times there only bound the work. Two drivers left render-pass entries
unwritten or zero: Metal, and KosmicKrisp, which wrote zero for both
in-pass timestamps in 199 of 200 runs of a probe and failed P1's
render-continuation test in 10 of 40 runs. An unwritten entry reported as
a time makes a profile lie.

## 2. Synchronization

**RHS1: Global barriers.** `barrier(before, beforeAccess, after,
afterAccess)` **must** make every write in the `before` stages of commands
recorded earlier on the queue, of the kinds in `beforeAccess`, visible to
accesses of the kinds in `afterAccess` in the `after` stages of later
commands, and **must** order their execution. The `before` scope includes
logically earlier stages and the `after` scope logically later ones.

**RHS2: No barrier inside a render pass.** A barrier recorded inside a
render pass is a programmer error on every backend, and the debug mode
**must** report it.

**RHS3: Results for the CPU.** For the CPU to read data a submission wrote,
the submission **must** end the writes with `barrier(…, Stage.host,
Access.hostRead)`, and the CPU **must** wait for the submission's completion
point before reading. Waiting for a timeline point **must** be the only way
the CPU observes GPU completion.

**RHS4: The CPU against work in flight.** The CPU **must not** write memory
or descriptor slots that a submitted command buffer reads, or read memory it
writes, until the submission's completion point is reached.

**RHS5: Between submissions.** A submission that reads what an earlier
submission wrote **must** wait for the earlier submission's completion
point, whether the two run on one queue or on two. Submission order alone
**must not** be relied on for memory visibility.

_Rationale:_ RADV ends each submission with a wait for idle, so the race
never showed on one queue there. Across queues it corrupted every
iteration.

**RHS6: One layout.** Every texture **must** be usable by every command and
every shader access its usage flags allow, at any time after
`initializeTexture`, without a layout change. The API **must** have no
layout transitions.

_Rationale:_ On RDNA 4 the general layout cost nothing measurable against
optimal layouts, and compressed content stayed compressed.

**RHS7: The hazard corpus.** Every backend **must** pass the hazard corpus:
each scenario's correct variant, recorded with the barrier or timeline wait
this page names, **must** produce the expected result in every iteration.
