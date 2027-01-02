---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Commands and synchronization

## Introduction

A command buffer records draws, dispatches, copies, render passes, barriers
and timestamps, and a submission hands it to a queue. Recording is where a
program spends its CPU time, and the model keeps it cheap: a draw is a PSO
already bound, a root pointer and a count. The rules that matter are those
about state that does not survive a boundary — a render pass, a native
encoder — because the backends disagree there unless the contract decides.

Synchronization has two tools. On one queue, a barrier orders every earlier
command in its source scope, in its submission or an earlier one, against
every later command in its destination scope; it names no resource. Between
queues and with the CPU, timeline points order work
([submission](./submission.md)). Images stay
in one general layout, so neither tool ever changes a layout. The second half
of this page states which pairs of accesses need which tool, and the [hazard
corpus](../../glossary.md#hazard-corpus) is their acceptance suite.

## 1. Recording

**RHC1: Pools and command buffers.** A command pool **must** be created for
one queue, and its command buffers **must** be submitted only to that queue.
A command buffer **must** be recorded from its pool by one thread at a time
([RHG3](./SPEC.md#_4-requirements-that-span-the-topics)). A command buffer
**must** be accepted at most once (RHQ14); a rejected one **may** be submitted
again, unless it is poisoned (RHC11), or discarded. Resetting a pool **must**
discard every
command buffer recorded from it, submitted or not, and **must** happen only
after every accepted submission of its command buffers has been observed
complete ([RHQ4](./submission.md#_1-queues-and-submissions)) and the
`submit` call of each has returned: a pool is in use by every `submit` that
names one of its command buffers until that call returns, even when another
thread has observed the submission's point before then
([RHG7](./SPEC.md#_4-requirements-that-span-the-topics)). A command buffer
that is recorded but never accepted uses what it names until its pool is reset
or destroyed, but for the handles of a lease that has ended
([RHW2](./presentation.md#requirements)).

**RHC2: What a command captures, and what the GPU reads later.** A command
**must** capture its arguments when it is recorded: the root address, the
GPU ranges, the counts and the PSO. Root data, everything reachable from it,
and the descriptor slots a shader indexes are read by the GPU when the
command runs. The CPU **must not** write any of those bytes or slots from
the moment the first submission that may read them is accepted until that
submission's completion point is observed
([RHS4](#_2-synchronization), [RHD4](./descriptors.md#requirements)); writes
before the submission **must** happen before the `submit` call on the host;
a write not so ordered is a programmer error from the start of that call.
What the GPU writes through a root follows the ordinary dependency rules of
section 2 and is not frozen.

Lifetimes follow the same split. Every object a command names when it is
recorded — its PSO, its attachments, the heaps of its GPU ranges, the range
holding its root — **must** stay alive from the recording until the command
buffer's accepted submission has been observed complete, or until its pool is
reset or destroyed if it was never accepted; a lease's handles are excepted,
since a lease **may** end before ([RHW2](./presentation.md#requirements)). An
object reached
only at execution — through a descriptor slot, or through an address read
from root data or from memory the GPU wrote — **must** be alive from the
acceptance of the first submission that may reach it until that submission's
completion point is observed, and is not pinned before: a slot rewritten
before the submission names its new object, and the old one **may** be
destroyed. Liveness through slots and root data is decided from the slots
and the host-written bytes as they stand at the `submit` call, never from
bytes no one has written. Before the native call, the backend and the debug
mode's replay (RHV3) **must** capture the host-known inputs that submission
and replay need, the slots and the host-written root bytes a submission
reaches among them: the GPU can run the work, and the host rewrite a slot
after observing it, before that call returns. For data the GPU produces — a
root written by that submission or an earlier one, indirect arguments, an
address read from memory the GPU wrote — they **must** capture only its
address, its declared spans, the stages that read it and its provenance,
and **must not** read that data on the CPU or scan the memory reachable
from it. A command's direct reads of a root's declared ranges stay exact
(RHV2); what it reaches through data the GPU produced is incomplete
coverage, and that object's liveness is the program's obligation.

_Rationale:_ A program streams roots and slots into memory a recorded but
not yet submitted command buffer will read; the freeze starts at
submission, so that stays legal. A dispatch writing a fresh output through
its root needs no barrier before it, which a rule freezing every reachable
byte would forbid.

**RHC3: Render passes.** `beginRenderPass` **must** take at least one
attachment and at most eight colour attachments, and **must** set the
viewport, the scissor, the depth-stencil state and the blend constants to the
values of [RHG14](./SPEC.md#_5-the-portable-profile). `setViewport`,
`setScissor`, `setDepthStencil` and `setBlendConstants` **must** have no
effect outside a render pass. A _render view_ is one mip level and one slice
of a texture made to be attached, a slice being an array layer or, here alone
([RHG10](./SPEC.md#_5-the-portable-profile)), one depth plane of a 3D
texture's level; creating one of anything else **must** return null. Each
colour attachment **must** be a view, never null, of a
format with a colour aspect, and the depth-stencil attachment one of a format
with a depth or a stencil aspect, or null where the pass has none. No two
colour attachments **may** be the
same [subresource](#_2-synchronization), through one view or two, so neither
two depth planes of one 3D mip level
([RHI-D253](./decisions.md#rhi-d253-what-a-subresource-is)). The render
area **must not** be empty and **must** lie within every attachment. An extent
of 0 × 0 ends at the smallest width and the smallest height among the
attachments, each taken at its mip level, and one with a single zero is empty.
A pass that breaks one of these rules is a programmer error and **must**
poison the command buffer with `invalidArgument` (RHC11).

When a pass begins, a load keeps what the render area holds, a clear sets it
and a discard leaves it undefined; when it ends, a store keeps it and a
discard leaves it undefined. None of them **may** change a texel outside the
render area. They are made once in a suspended pass (RHC5), as its first
segment begins and as its last ends, and those of an aspect the format lacks
are ignored, with its clear value. For the rules of section 2 a load is a
read, and every other one, a store included, a write, of the whole subresource
in `colorOutput` or `depthStencilTests`, a draw or none (RHS2). A draw adds
accesses to the same subresources in the same stages, by the PSO and the
depth-stencil state it is drawn with and whatever pixels it covers. Of a
colour attachment it is a write where the write mask selects at least one
component that the format has. It is then also a read where the target is
blended, whatever the factors, since a blend uses
the destination ([RHG12](./SPEC.md#_5-the-portable-profile)), or where the
mask leaves out another of the format's components. With none selected it is
no access, blended or not. Of the depth-stencil attachment it is a read where
the depth
test or the stencil test is on, whatever it compares, and a write where the
depth test is on and
writes depth, or the stencil test is on with a write mask other than zero and,
for either face, an operation other than to keep
([RHI-D278](./decisions.md#rhi-d278-a-pass-ends-what-came-before-it-as-it-ends)).
A depth or
stencil test of an aspect the pass lacks
counts as switched off, and with the depth test off no depth is written
([RHI-D250](./decisions.md#rhi-d250-what-a-pass-does-to-its-attachments)).

**RHC4: PSO binding across a render pass.** A render pass boundary **must**
end the current PSO selection. A draw or dispatch **must** be preceded by a
`bindPso` recorded in the same command buffer, and a dispatch after a render
pass by one recorded after that pass. A draw or dispatch without such a
binding is a programmer error on every backend, which the debug mode
**must** report. So is a draw other than `drawMesh` whose bound raster PSO has no
vertex stage and, on a device with mesh shading, a `drawMesh` whose bound raster PSO
has no mesh stage, and so is any draw whose bound raster PSO has not the pass's
targets: as many colour targets, each of its attachment's format, and the format
of the depth-stencil attachment, or none where the pass has none.

_Rationale:_ On Metal a render pass ends the compute encoder and its
bindings; the Vulkan backends keep them. Stating the rule for every backend
makes a program that relies on Vulkan's behaviour wrong everywhere, and the
debug mode finds it on any backend instead of a crash on Metal. A dispatch
with no PSO ever bound crashed lavapipe outright.

**RHC5: Suspended render passes.** A segment that suspends leaves its render
pass to the next one, which resumes it. In the one sequence of a submission's
commands (RHQ2), a segment that suspends **must** be followed at once by one
that resumes, with no command of any kind between them, and a segment **must**
resume only so: the first of a pass does not resume, the last does not
suspend, and no pass is left suspended at the submission's end. What records
nothing is no command here: an empty command
([RHG1](./SPEC.md#_4-requirements-that-span-the-topics)), a setter outside a
pass (RHC3), and the end of one command buffer and the beginning of the next.
The two **must**
have the same description apart from suspending and resuming: the same view
handles in the same order, the same render area, as RHC3 resolves it, the same
load and store operations of every aspect the attachments have, and, for each
of them that is cleared, the same clear value as passed, bit for bit. What
RHC3 ignores is not compared, and the backend **must** give the driver one
value for it in every segment.

A submission that breaks these rules is a programmer error, one however many
of them it breaks, and the debug mode **must** report it at the `submit`,
before the native call. A `submit` refused for its arguments, or for a buffer
that failed (RHC11), is not checked for it
([RHI-D255](./decisions.md#rhi-d255-a-suspended-pass-is-a-chain-in-the-submission)).
A submission with that error is not replayed
([RHV3](./debug.md#_1-the-tracker)), so it adds no hazard, there or later
([RHI-D269](./decisions.md#rhi-d269-a-broken-chain-is-not-replayed)): it
leaves no access and subsumes none, and no use in it is reported for a missing
initialization. Each `initializeTexture` in it counts as done all the same
once it is accepted, in the order of its commands and but for the write: what
it makes of its texture and of the others over its bytes is as for any other
initialization ([RHM8,
RHM9](./memory.md#_2-texture-heaps-and-placement),
[RHI-D272](./decisions.md#rhi-d272-an-initialization-in-a-broken-chain-counts)).

_Rationale:_ Vulkan forbids every action and synchronization command, a copy
included, and every other render pass between a suspending and a resuming
segment, so a rule that only orders the segments admits a program the driver
rejects. It allows a state command there, such as a PSO's bind, which this
rule forbids too, so that one sentence covers every command, and which the
debug mode alone finds. It requires the segments' rendering
information to match but for those flags.

**RHC10: Where each command may be recorded.** The commands **must** be
legal only where this table allows, inside or outside a render pass and in
a command buffer whose pool's queue (RHC1) is of a kind the table names
([RHQ1](./submission.md#_1-queues-and-submissions)), and any other place is a
programmer error the debug mode **must** report, but for a timestamp on a
queue without valid bits, which is a lack of support (RHC8):

| Commands                                                                                                                          | Render pass | Queues                                                                                                     |
| --------------------------------------------------------------------------------------------------------------------------------- | ----------- | ---------------------------------------------------------------------------------------------------------- |
| `beginRenderPass`                                                                                                                 | outside     | general                                                                                                    |
| `endRenderPass`                                                                                                                   | inside      | general                                                                                                    |
| draws (direct, indexed, indirect), `bindPso` of a raster PSO, `setViewport`, `setScissor`, `setDepthStencil`, `setBlendConstants` | inside      | general                                                                                                    |
| dispatches, `bindPso` of a compute PSO                                                                                            | outside     | general, compute-only                                                                                      |
| blits                                                                                                                             | outside     | general                                                                                                    |
| copies, `initializeTexture`, barriers                                                                                             | outside     | general, compute-only, copy-only                                                                           |
| `setTextureDescriptorHeap`, `setSamplerDescriptorHeap`                                                                            | either      | general, compute-only                                                                                      |
| timestamps (RHC8)                                                                                                                 | either      | general; compute-only and copy-only where the capability record reports non-zero valid bits for that queue |

At most one render pass is open in a command buffer, and a pass, a segment
that suspends included, **must** be ended in the recording that began it. In
every build a `beginRenderPass` inside a pass and an `endRenderPass` outside
one **must** poison the command buffer with `invalidArgument` (RHC11), and so
does an `end` with a pass open, which makes no native call and returns that
value. An `end` whose command buffer is poisoned already or has lost a lease
([RHW2](./presentation.md#requirements)), or that begins after an observed
loss, has its own result and is no such error
([RHI-D251](./decisions.md#rhi-d251-a-pass-begins-outside-and-ends-inside)).

A copy between memory and a depth or stencil texture **must** be recorded only
on a general queue. A barrier on a compute-only or copy-only queue
keeps only the stages and access kinds that queue offers
([section 3](#_3-stages-and-access-kinds)).

_Rationale:_ Vulkan accepts a blit only from a pool whose queue family
supports graphics, a timestamp only on a family with non-zero valid bits
(`VUID-vkCmdWriteTimestamp2-timestampValidBits-03863`) and at a stage the
family supports (valid usage 03860), and a device-address copy between
memory and a depth or stencil aspect only on a family that supports
graphics (`VUID-vkCmdCopyMemoryToImageKHR-commandBuffer-13106` and its
`vkCmdCopyImageToMemoryKHR` twin, `VUID-vkCmdCopyImageToMemoryKHR-commandBuffer-13106`).

Descriptor heaps set in a command buffer **must** stay set across render
pass boundaries until the command buffer ends. Nothing set in one command
buffer **must** carry into another. Two draws of one render pass **must not** make conflicting accesses
(RHS1) other than through the pass's attachment operations, which
rasterization order keeps (RHS2), and no draw **may** sample, read or write as
storage a texture its pass attaches, a depth attachment no draw writes
included, since the pass's end writes it (RHC3). That last rule is for the
whole texture, its other mip levels and slices too, and is the program's to
keep: the debug mode reports of it only what conflicts with the pass's own
accesses (RHV3), a read of an attached subresource among them, and nothing of
another subresource. A program that needs either ends the pass, records a
barrier and begins a pass that loads the attachments.

**RHC6: Addresses in commands.** Indexed draws **must** take their indices,
and indirect draws and dispatches their arguments, as GPU ranges. A range
**must** satisfy [RHM4](./memory.md#_1-gpu-heaps) and the alignment of its
argument type, a draw's index range **must** hold every index it takes, and an
indirect dispatch's range its one record.
Indirect
arguments **must** use the layouts of Vulkan's
`VkDrawIndirectCommand`, `VkDrawIndexedIndirectCommand` and
`VkDispatchIndirectCommand` on every path. An indirect command's stride
**must** be a multiple of 4 and at least its record's size, which a stride of
zero stands for, its range **must** hold `count` records at that stride, and
one of no records is empty
([RHG1](./SPEC.md#_4-requirements-that-span-the-topics)). Whether the CPU or
the GPU writes the
counts, an indirect draw **must** have at most 65,535 records, a dispatch and
a `drawMesh` at most 65,535 workgroups in each dimension, and a `drawMesh` at
most 2^22 in all. A draw's vertex and instance numbers, its first vertex,
vertex offset or first instance added, **must** lie within 0 to 2^32 − 1.

What the GPU reads is the program's to keep within these limits: the fields of
an indirect record, whoever wrote it, and the indices. The debug mode **must**
check what the call itself gives: of a direct command its counts, its first
vertex and instance and its index range; of an indirect one the count of
records, the stride and its ranges. Each range is checked for its place, its
alignment and its length. The index range of a direct draw **must** hold
`firstIndex + indexCount` indices, or none where the count of its indices or
of its instances is zero, whatever `firstIndex` is, and a range of arguments
`(count − 1) × stride` bytes and one record, or none where `count` is zero,
which is decided before one is taken from it
([RHI-D267](./decisions.md#rhi-d267-what-a-count-of-zero-asks-of-a-range)). A
record has no such exception. In every record of an indirect indexed draw
`firstIndex + indexCount`, added without wrapping, times the index's width
**must** lie within the index range, and in every record of an indirect
dispatch each dimension within its limit, whatever the record's other fields
are, a count of zero among them. That too is the program's to keep, and the
debug mode does not report it
([RHI-D270](./decisions.md#rhi-d270-a-record-of-no-work-keeps-its-bounds)). An
indirect indexed draw with a record
reads, for section 2 and the replay (RHV3), the whole index range it is given,
whatever its records take, and every indirect command the bytes of its records
and not those between them
([RHI-D260](./decisions.md#rhi-d260-what-the-debug-mode-knows-of-an-indirect-command)).
A count of records above one needs the
`multiDrawIndirect` feature on
the Vulkan paths, which their predicates require (RHB1, RHB16); Metal
issues one native draw per record. The portable shader interface has no
draw index: a shader tells the records of one call apart by their first
instance, which every path honours. `drawMesh` draws with a mesh PSO, its
`groups` counting the workgroups of the PSO's first stage; on a device without
mesh shading it **must** poison the command buffer with `unsupported` (RHC11).

**RHC7: Copies.** The command set **must** include copies from memory to
memory, from memory to a texture region and from a texture region to memory,
each with byte offsets and pitches, and a copy and a scaled blit from one
texture region to another, with nearest or linear filtering. Which formats a
copy and a blit pair, what region each takes, in which units, and what becomes
of any other are [RHG10 and RHG11](./SPEC.md#_5-the-portable-profile). The
source and destination of one copy **must not** overlap, and a texture
**must** have the usage of its side. A copy from memory to
memory whose two ranges differ in size **must** poison the command buffer with
`invalidArgument` (RHC11). A row pitch **must**
be a whole number of the
format's texel blocks and hold a row of the region's blocks, and a slice
pitch a whole multiple of the row pitch that holds a slice of its rows, and a
pitch of zero stands for the smallest of these; any other pitch is a
programmer error, which **must** poison the command
buffer with `invalidArgument` and which the backend **must not** repack. The
row pitch **must** be at most 2^31 − 1 bytes, the row pitch in
texels and the slice pitch in rows **must** fit in 32 bits, the slice pitch
counted in texel rows, its rows of blocks multiplied by the block height,
and the last byte the copy touches **must** lie within its memory range,
computed with 64-bit arithmetic; the backend **must** check each, and a pitch
that breaks one is the same error, with the same result. For the rules of
section 2 the copy's access to memory is to the bytes of the region's rows of
blocks, all in one access: not to those that the pitches leave between rows or
slices, nor to the rest of the range it is given
([RHI-D279](./decisions.md#rhi-d279-a-copy-accesses-the-bytes-of-its-rows)). A
memory offset
**must** be a multiple of the
block size, and also of 4 on a copy-only queue and, on every queue, for a
depth or stencil format.

_Rationale:_ Effects read scratch targets as textures, and text-lab's loupe
scales a region of the frame; without a texture copy each costs a round trip
through memory. Vulkan's copies take a row length in texels, so a byte
pitch between whole blocks has no native form: P1's conversion turned a
pitch of 5 into 4 and read the second row from the wrong byte (RHI-D65).
Vulkan also caps a copy's row in bytes at 2^31 − 1 (valid usage 09108 of
the address copies and of the buffer copies), so a row pitch of 2^31 bytes, 2^29 texels of RGBA8, fits both
native counts and still breaks the copy.

**RHC11: Failures while recording.** Recording **must not** allocate beyond
what the pool reserved when it was created, or by `reservePool`. Past the
command buffers reserved, `beginCommands` **must** return an _overflow
buffer_, which stands for the failure and is no recording: it has no state, so
a command recorded into it is dropped unchecked and unreported, at any time,
and on a live device every `end` of it returns `outOfMemory`. Any number of
such calls **may** return the same one
([RHI-D195](./decisions.md#rhi-d195-an-overflow-buffer-is-not-a-recording)). A
`submit` **must** judge its arguments first, this buffer's pool among them
([RHG1](./SPEC.md#_4-requirements-that-span-the-topics)), and then return the
error of the first buffer it names that has one, an overflow buffer's
`outOfMemory` included, however often it is named, with nothing handed to the
driver. A command that would need more **must** fail with `outOfMemory`, one
whose formats or filter [RHG11](./SPEC.md#_5-the-portable-profile) does not
allow, whose pitches or sizes RHC7 does not, whose render pass RHC3 does not,
that begins a render pass inside another or ends one outside any (RHC10), that
writes a timestamp slot twice or one its pool lacks (RHC8), or that names a
null handle (RHG1) with `invalidArgument`, a timestamp on a queue that has
none, whatever its slot, or
a `drawMesh` on a device without mesh shading, with `unsupported`, and a
failed native call, that of `end` included, gives the
value [RHQ14](./submission.md#_1-queues-and-submissions) maps its result to. A
failure **must** poison its command
buffer: the command and every later one are dropped, that is, not recorded, so
they use nothing ([RHG7](./SPEC.md#_4-requirements-that-span-the-topics));
`end` returns the first failure's value, and `submit` rejects the buffer with
that value (RHQ14). These checks of a command's arguments come before any
space is reserved. The debug mode checks the command that poisons a recording
like any
other, so each independent error of it that RHV4 lists gets its one report
there. A lack of support is itself no such error and adds no report: it is an
ordinary failure, told to the diagnostic callback, and the command it refuses
is checked for the others all the same. A command that names an ended lease's
handle gets that one report ([RHW2](./presentation.md#requirements)), and one
that enters a recording already poisoned is checked for nothing else. Ending a
recording already poisoned, or one with a pass open, makes no native call, and
on Metal its pool finishes the native encoding as
RHW2 says
([RHI-D155](./decisions.md#rhi-d155-the-command-that-poisons-is-still-checked)).
An `end` or a `submit` that begins after a loss has been observed returns
`deviceLost` instead ([RHQ6](./submission.md#_2-device-loss)); the outcome of
a `submit` admitted before is RHQ16's. A poisoned buffer
**may** only be discarded by resetting its pool.

_Rationale:_ A draw skipped after a failure leaves the frame wrong with no
value to say so, and a later draw cannot tell which state the failed command
left. Poisoning gives the failure one place to surface, before anything
runs.

**RHC8: Timestamps.** `writeTimestamp` **must** write a GPU time, in ticks of
the capability's timestamp period, no earlier than the completion of the
selected stage of every earlier command of its command buffer. The stage is a
lower bound: the time
**may** be that of any later moment, so a program **must not** read it as the
moment the stage ended. The selection **must** be one stage that both the device and the command
buffer's queue offer ([section 3](#_3-stages-and-access-kinds)) other than
`host`, or `allCommands`, which stands for every stage both offer, so a
compute-only queue selects no vertex or fragment stage, and a device without
mesh shading no mesh or task stage; any other, `host`, no
stage or a set of several included, is a programmer error the debug mode
**must** report. Inside a render pass
only the vertex and fragment stages **may** be selected, and any other
there is a programmer error the debug mode **must** report too (RHV4). A timestamp slot **must** read back
as absent, never as a time, when the driver did not write it in the
submission being read, wrote it as zero, or wrote it in an earlier use of the
slot, and so **must** one the pool does not have, one of a command buffer
never accepted, and any on a lost device. The program **must** read a slot
only once its submission has been observed complete. The capability record
**must** report the number of valid bits
for each queue, and a timestamp **must** be written only on a queue whose
count is not zero: on any other it **must** poison the command buffer with
`unsupported`, whatever its stage and its slot. On a queue that has timestamps, a slot **must** be written at most once in
one recording of a
command buffer, and a second write, or one to a slot the pool does not
have, is a programmer error that **must** poison it with `invalidArgument` (RHC11). A difference of two times **must** be taken
modulo that width. Times **may**
be compared only within one queue and one precision class (RHC9).

A backend **must** lower the grouped stages to the last native stage they
hold: on Vulkan `depthStencilTests` to `LATE_FRAGMENT_TESTS`, `transfer` to
`ALL_TRANSFER` and `allCommands` to `ALL_COMMANDS`, every other stage to the
one of its name. Metal's marker outside a render pass takes no stage: it
follows all earlier work of its command buffer, and so bounds every stage;
inside one, `vertex` and `fragment` are the native stages
([RHI-D113](./decisions.md#rhi-d113-a-timestamp-s-stage-is-a-lower-bound)).

**RHC9: Timestamp precision.** The capability record **must** report, per
path, one of two precision classes for timestamps outside and inside render
passes, or that it has none there (RHB1), and a program **must not** compare
times across classes:

| Path            | Outside a render pass                              | Inside a render pass                                       |
| --------------- | -------------------------------------------------- | ---------------------------------------------------------- |
| Vulkan heap     | _stage_: no earlier than the selected stage        | _stage_                                                    |
| Vulkan emulated | _stage_                                            | _stage_; KosmicKrisp writes zero for most entries (absent) |
| Metal           | _boundary_: a command-buffer marker, with no stage | _stage_, vertex or fragment only; some entries unwritten   |

_Rationale:_ Vulkan takes one stage and lets an implementation write the time
at any logically later one
([vkCmdWriteTimestamp2](https://docs.vulkan.org/refpages/latest/refpages/source/vkCmdWriteTimestamp2.html),
`VUID-vkCmdWriteTimestamp2-stage-03859`), and Metal's in-pass marker may
include later related stages
([writeTimestamp](<https://developer.apple.com/documentation/metal/mtl4rendercommandencoder/writetimestamp(granularity:after:counterheap:index:)>)).
Metal records stageless markers outside render passes, so its times there only
bound the work. Two drivers left render-pass entries
unwritten or zero: Metal, and KosmicKrisp, which wrote zero for both
in-pass timestamps in 199 of 200 runs of a probe and failed P1's
render-continuation test in 10 of 40 runs. An unwritten entry reported as
a time makes a profile lie, and so does a stale one from the slot's last
use. A hypothesis, untested since no owned device has a copy-only queue:
there Vulkan lets no command buffer reset a query
(`VUID-vkCmdResetQueryPool-commandBuffer-cmdpool`), so the Vulkan backends
would have to reset a copy-only queue's timestamp slots from the host to
keep RHC8's absent result.

## 2. Synchronization

The rules below speak of _accesses_: a command reading or writing bytes of
a GPU heap, a texture's subresources or a descriptor slot, in one pipeline
stage and of one access kind. A _subresource_ is one mip level of one array
layer of a texture, a cube's face being a layer, with all its aspects, and all
depth planes of a 3D texture's mip level are one
([RHI-D253](./decisions.md#rhi-d253-what-a-subresource-is)). Two accesses
_conflict_ when they touch an overlapping byte or one subresource, whatever
texels of it each touches, and at least one writes. Accesses to
different textures conflict when their placements overlap in a texture heap
(RHM9). The invocations inside one dispatch or draw are
unordered, and no barrier orders them. Two accesses by different invocations
of one command to one byte or texel, one of them a write, **must** both be
atomics of [RHP12](./pipelines.md#_1-shader-binaries) at device scope; any
other such
pair is a programmer error with an undefined result, which no conformance
test executes. Attachment accesses are the exception, ordered by rasterization
order (RHS2). One invocation's own accesses are
ordered in program order, so an in-place update such as `x[i] += v[i]` is
legal. A shader write of one command that overlaps the index data or the
indirect arguments the same command reads (RHC6) is a programmer error with
an undefined result, whether or not the fetch could have come first; a
separate command that writes them, followed by a barrier, is the legal
form. Apart from these, accesses of one command conflict with nothing.

**RHS1: Global barriers.** `barrier(before, beforeAccess, after,
afterAccess)` **must** order the execution of every command earlier in
submission order on its queue — earlier in its submission (RHQ2), or in an
earlier submission to that queue (RHS5) — in the `before` stages and every
logically earlier one, before every later command on that queue in the
`after` stages and every logically later one. It **must** make the writes of the kinds in
`beforeAccess`, made in the `before` stages, visible to accesses of the
kinds in `afterAccess` in the `after` stages exactly as named: visibility
does not extend to logically later stages. Conflicting accesses within a
submission **must** be ordered so, and across submissions as RHS5 says:

| Earlier access | Later access | Needs                                                                                   |
| -------------- | ------------ | --------------------------------------------------------------------------------------- |
| write          | read         | a chain of barriers ordering execution, with the write made visible to the read's stage |
| write          | write        | the same, with the first write made visible to the second's stage                       |
| read           | write        | a chain of barriers ordering execution; the access kinds **may** be empty               |

A chain is a sequence of barriers in which each barrier's `after` stages,
with every stage logically later than one of them, share at least one stage
with the next barrier's `before` stages and every stage logically earlier
than one of them. A write is made visible to a later access when
some barrier of the chain names the write's stage and kind in `before` and
`beforeAccess`, and that barrier or a later one of the chain names the
access's stage and kind in `after` and `afterAccess`.

Each access kind that a barrier names on a side **must** be valid, by [the
stage and access table](#_3-stages-and-access-kinds), in at least one of the
stages it names on that side, `allCommands` standing for every stage but
`host`. A barrier with a kind valid in none of them is a programmer error, one
however many it has. This is judged on the barrier as it is given, and a stage
that the device or the queue does not offer counts. Every other rule here
reads a barrier's `before` and `after` stages as its effective stages, and its
`beforeAccess` and `afterAccess` as its effective access kinds ([section
3](#_3-stages-and-access-kinds)), taken before any widening to logically
earlier or later stages and before any intersection of a chain
([RHI-D261](./decisions.md#rhi-d261-a-barrier-is-judged-as-it-is-given)).

_Rationale:_ A compute write made visible to the vertex stage is not visible
to a fragment read in Vulkan, though the barrier's execution scope covers
fragment; the earlier wording let a program assume it was. Chaining by
intersecting widened scopes rests on Khronos' synchronization validation,
which was clean on such a chain on all three owned devices; Vulkan's text
chains two barriers when the operations in their scopes intersect, which
leaves unsettled a chain with no work between the barriers
([Q10](./decisions.md#q10-barrier-chains-with-no-work-between)). A rule
that the first cover the second rejected 1,118 of 1,476 two-barrier
programs Vulkan orders
([RHI-D56](./decisions.md#rhi-d56-a-barrier-chain-needs-intersecting-scopes-as-in-vulkan)).

**RHS2: Inside a render pass.** A barrier recorded inside a render pass is a
programmer error on every backend, and the debug mode **must** report it.
Within one render pass, all its segments included (RHC5), an implicit
dependency orders, for each attachment, the operation that begins the pass,
the draws' accesses to the attachment in rasterization order, and the
operation that ends it, each with its writes visible to the next, whether or
not a draw comes between. It orders no shader, index or indirect access.

An access outside the pass is ordered against each of these by RHS1 and RHS5.
A barrier before a pass that loads and stores a colour attachment therefore
makes an earlier write visible to `colorRead` for the load and to `colorWrite`
for the store, and one before a pass that clears and stores it to `colorWrite`
alone, or to both where a draw of the pass reads the attachment (RHC3); one
after the pass makes the store's `colorWrite` visible.
`depthStencilRead` and `depthStencilWrite` serve the depth-stencil attachment
in the same way
([RHI-D254](./decisions.md#rhi-d254-a-pass-orders-its-own-attachment-accesses)).

**RHS3: Results for the CPU.** For the CPU to read data a submission wrote, a
`barrier(…, Stage.host, Access.hostRead)` **must** follow the writes, and the
CPU **must** observe a point that certifies the submission of that barrier
([RHQ4](./submission.md#_1-queues-and-submissions)), by a wait or a query,
before reading. On the writer's queue the barrier makes the writes visible as
RHS1 says, by itself or at the end of a chain. Or it follows, on any queue,
the writer's own among them, a wait that covers the writer's submission
(RHS5), in the submission that waits or a later one of its queue: the wait has
ordered the writes before every stage there and made them visible to the
device, so the barrier need not name their stage or kind, only some effective
stage other than `host` in `before`
([RHI-D274](./decisions.md#rhi-d274-a-barrier-after-a-wait-serves-the-host),
[RHI-D298](./decisions.md#rhi-d298-so-does-one-on-the-writer-s-own-queue)).
An observation **must** be the only way the CPU
learns of GPU completion.

**RHS4: The CPU against work in flight.** The CPU **must not** make an
access that conflicts with an access of an accepted submission — a write
to memory or a descriptor slot it reads, a read or a write of memory it
writes — until the submission's completion point is observed. CPU writes
reach a submission's commands only if they happen before the `submit` call
on the host; the thread that writes and the thread that submits **may**
differ if the host orders them. Mapped memory is coherent (RHM2), so the
API has no flush or invalidate.

**RHS5: Between submissions.** Two conflicting accesses in different
submissions — read then write, write then read, or two writes — **must** be
ordered on the device by a barrier or a timeline wait. On one queue a
barrier is enough, with the visibility RHS1 requires, since its first
scope reaches back into earlier submissions to that queue in submission
order (RHS1); submission order alone orders nothing, though it carries a
wait's reach, as below. Across queues only waits order. A wait for point
(T, v) _covers_ every submission that signalled T at a value up to v
(RHQ3), every submission to the same queue before one of those, whatever
timeline it signalled, since a signal covers every earlier submission on
its queue, and every submission those are ordered after, transitively, so
a wait for a join submission's point (RHQ2) covers everything the join
waited for. A wait **must** order every submission it covers before every
command, in every stage, of its own submission and of every later
submission to its queue, and make all their device writes visible to every
device access there: no barrier is needed after it, and a wait made in an
earlier submission to the queue, an empty one included, serves the later
ones. The host still needs RHS3's barrier to read what they wrote. A host
observation orders no device access, even of a submission whose `submit`
call follows it ([RHQ4](./submission.md#_1-queues-and-submissions)).
Initialization ([RHM8](./memory.md#_2-texture-heaps-and-placement)) is a
write like any other. A wait that a third submission makes orders nothing
for the two unless the later one is that third submission, a later
submission to the third's queue, or ordered after one of them.

_Rationale:_ Vulkan defines a barrier's scopes in submission order, which
spans the submissions of one queue, so a barrier there costs less than a
semaphore wait and orders as much
([RHI-D68](./decisions.md#rhi-d68-on-one-queue-a-barrier-orders-against-earlier-submissions));
whether Metal 4's queue barriers do the same is unverified. Across queues
P3's scenarios without a wait corrupted every iteration on RADV, and an
observation makes results visible to the host, not to another queue
([RHI-D58](./decisions.md#rhi-d58-an-observation-certifies-to-the-host-and-orders-no-device-work)).
Vulkan's wait reaches every later command in submission order, in its
stages and for all device accesses, and its signal every earlier command
of its queue: a wait alone, and a wait in an earlier empty submission,
were clean under synchronization validation on two RADV queues
([RHI-D70](./decisions.md#rhi-d70-a-timeline-wait-orders-every-later-command-of-its-queue),
[RHI-D75](./decisions.md#rhi-d75-a-wait-covers-the-whole-prefix-of-the-signalling-queue));
Metal 4's equivalent is unverified, and gates the Metal backend (RHB12).

**RHS6: One layout.** Every texture **must** be usable by every command and
every shader access its usage flags allow, at any time after
`initializeTexture`, without a layout change. The API **must** have no
layout transitions.

_Rationale:_ On RDNA 4 the general layout cost nothing measurable against
optimal layouts, and compressed content stayed compressed.

**RHS7: The hazard corpus.** Every backend **must** pass the hazard corpus:
each scenario's correct variant, recorded with the barrier or timeline wait
this page names, **must** produce the expected result in every iteration.

## 3. Stages and access kinds

The stages of `Stage` **must** be logically ordered as follows. For draws with
a vertex stage: `indirect`, `indexInput`, `vertex`, `depthStencilTests`,
`fragment` and `colorOutput`. For draws with a mesh stage, where offered:
`indirect`, `task`, `mesh`, `depthStencilTests`, `fragment` and `colorOutput`.
Neither `indexInput` nor `vertex` is logically before or after `task` or
`mesh` ([RHI-D258](./decisions.md#rhi-d258-index-input-is-no-mesh-stage)).
`depthStencilTests` holds both the early tests, before `fragment`, and the
late ones, after it, and **must** be treated as both. For dispatches:
`indirect`, then `compute`. `transfer` and `host` stand apart: neither is
logically before or after another stage. `allCommands` names every stage
but `host`.

A device _offers_ a stage when it supports that shader stage: `task` and
`mesh` only where the capability record reports mesh shading, every other
stage on every device. A queue offers the stages of its kind
([RHQ1](./submission.md#_1-queues-and-submissions)): a general queue every
stage, a compute-only queue `indirect`, `compute`, `transfer` and `host`,
and a copy-only queue `transfer` and `host`. A barrier's _effective_
stages, on each side, are the stages it names that both its device and the
queue of its command buffer's pool (RHC1) offer; an empty set names no
stage, so that side orders against nothing and chains with nothing. Its
effective access kinds, on each side, are the kinds it names there that
the table below makes valid in at least one of that side's effective
stages; the others are dropped with the stages that carried them, since
emitting an access kind with no stage that allows it is invalid natively
(Vulkan's valid usage, such as 03909). A barrier from `compute` and `shaderWrite`
to `mesh` and `shaderRead` on a device without mesh shading, or to
`fragment` and `shaderRead` on a compute-only queue, is therefore legal,
and orders and makes visible nothing on its destination side. What is dropped
so is no error, and what RHS1 calls one is judged before anything is dropped.
The backend
and the debug mode (RHV3) **must** compute the effective stages and access
kinds the same way, before widening and intersection (RHS1).

| Access kind                             | Valid in the stages                             |
| --------------------------------------- | ----------------------------------------------- |
| `indirectRead`                          | `indirect`                                      |
| `indexRead`                             | `indexInput`                                    |
| `shaderRead`, `shaderWrite`             | `vertex`, `task`, `mesh`, `fragment`, `compute` |
| `descriptorRead`                        | `vertex`, `task`, `mesh`, `fragment`, `compute` |
| `colorRead`, `colorWrite`               | `colorOutput`                                   |
| `depthStencilRead`, `depthStencilWrite` | `depthStencilTests`                             |
| `transferRead`, `transferWrite`         | `transfer`                                      |
| `hostRead`                              | `host`, as a barrier's destination only         |

`shaderRead` **must** cover every read a shader makes through a root, a
pointer or a descriptor, uniform reads included. `allCommands` is valid with
every access kind but `hostRead`.
