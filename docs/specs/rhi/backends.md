---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Backends

## Introduction

The API has two backends and three paths. The Vulkan backend's heap path,
with descriptor heaps and device-address commands, is the reference: every
rule of the API maps onto one native call. Its emulated path runs the same
API on conformant Vulkan 1.4 drivers that lack those two extensions,
KosmicKrisp on macOS among them. The Metal backend runs it natively on Apple
GPUs through Metal 4. A program **must not** need to know which one it runs
on beyond the path the capability record reports, which selects its shader
binaries ([RHP1](./pipelines.md#_1-shader-binaries)). This page states what
each backend requires of the platform, where its implementation bends, and
how parity is checked.

The bends are deliberate. Where a backend cannot honour a rule natively, it
either emulates the rule or the rule becomes a limit that every backend
reports ([RHG5](./SPEC.md#_4-requirements-that-span-the-topics)), so that a
program correct by the capability record is correct everywhere.

## 1. Vulkan with descriptor heaps

**RHB1: Platform requirements.** The backend **must** require Vulkan 1.4
with `VK_EXT_descriptor_heap`, `VK_KHR_device_address_commands` and
`VK_KHR_shader_untyped_pointers`, and the features `descriptorHeap`,
`deviceAddressCommands`, `shaderUntypedPointers`, `bufferDeviceAddress`,
`scalarBlockLayout`, `timelineSemaphore`, `synchronization2`,
`dynamicRendering`, `maintenance4`, `maintenance5`, `multiDrawIndirect`,
`drawIndirectFirstInstance`, `independentBlend`, `fragmentStoresAndAtomics`,
`vertexPipelineStoresAndAtomics`, `shaderStorageImageReadWithoutFormat` and
`shaderStorageImageWriteWithoutFormat`: `independentBlend` because each
colour target of a raster PSO has its own blend state
([RHP5](./pipelines.md#_2-pipeline-state)), the stores and atomics for the
shader writes the [stage table](./commands.md#_3-stages-and-access-kinds)
allows in the `fragment` and `vertex` stages, the storage-image pair because
a storage slot takes its format from its last write
([RHD8](./descriptors.md#requirements)), not from the shader. This list, with
RHB16's, **must** hold every feature a clause of this specification relies on
without a query, and device creation
**must** enable each one explicitly. The other features the prototype
enables — `shaderDrawParameters`, `shaderInt16`, `shaderFloat16` and the
16-bit storage features — are relied on by no clause: a program whose shaders
use them checks the capability record. On this path and the emulated one
(RHB16) five more are optional, enabled where the device offers them, and the
capability record says so: `hostQueryReset` by a timestamp precision that is
not absent, `imageCubeArray` by the format table's uses of cube arrays,
`fullDrawIndexUint32` by a `maxIndexValue` above 2^24 − 1, and
`samplerAnisotropy` and `depthBiasClamp` by a capability each, without which a
sampler's write or a PSO's creation that asks for them **must** fail with
`unsupported`. It **must** use
`VK_KHR_unified_image_layouts` where offered, and the general layout
otherwise. On this path and the emulated one (RHB16), every native
timeline wait and signal **must** use `VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT`
as its stage mask, since a signal's first scope and a wait's second are
limited by it, and RHS5's reach into every stage and RHI-D75's prefix
rely on the whole scope.

**RHB2: Mapping.** The root **must** be pushed as an 8-byte push address per
draw or dispatch. Texture and sampler descriptor heaps **must** be ranges of
the device's resource and sampler heaps. Copies, index binds and indirect
commands **must** be device-address commands. On both Vulkan paths, a
barrier's `transfer` stage **must** lower to
`VK_PIPELINE_STAGE_2_ALL_TRANSFER_BIT`, which covers blits and clears as well
as copies.

_Rationale:_ An indirect indexed draw **may** be given an index range of no
bytes when its records name no index, and then has to run, since the GPU reads
the records. Vulkan binds a range of no bytes only with `nullDescriptor`, so
without it the backend binds a small aligned range of its own, set aside
before recording.

**RHB18: A wait's success on Vulkan.** Vulkan does not say whether a host wait
is one of the pending operations whose distance from the counter
`maxTimelineSemaphoreValueDifference` bounds. For a point farther than that
from the counter the backend **may** therefore read the counter at bounded
pauses in place of the native wait, with the same results. On both Vulkan
paths, a
`vkWaitSemaphores` that returns `VK_SUCCESS` **must** count as reaching its
point only once the timeline's counter, read with
`vkGetSemaphoreCounterValue` after the wait returns, is at least the
point; a lower value **must** mark the device lost, and the wait returns
`deviceLost` ([RHQ4](./submission.md#_1-queues-and-submissions)). A
`vkDeviceWaitIdle` that returns `VK_SUCCESS` on a device not known to be
lost **must** count as `waitIdle`'s observation only once every
timeline's counter, read after it returns, is at least that timeline's
last accepted value; a lower value **must** mark the device lost, and
[RHQ6](./submission.md#_2-device-loss) decides what `waitIdle` returns, as for
every loss a counter read of its own finds. Every counter the backend reads,
for a wait's confirmation, for `waitIdle` or for `queryTimeline`, that is
above the greatest value the backend has ever handed to the driver for
that timeline, its initial value included, **must** also mark the device lost,
and the call, `waitIdle` apart, returns `deviceLost`. The backend **must**
record that
greatest value, sequentially consistent, and then issue a sequentially
consistent fence before the native call that hands it to the driver, and
a reader **must** read the counter, then issue an acquire fence, then
load the bound, sequentially consistent, so that a value just signalled
never exceeds the bound it is compared with: loaded before the counter, a
bound can miss a value recorded and signalled in between and lose a
healthy device.

The fences are needed because the driver's calls are not
the library's atomics: a sequentially consistent load orders what follows
it, not the driver's plain read before it, and a native call need not
contain a barrier, so on a weakly ordered host the two loads, or the
record and the call, can take effect in the other order. The reader's
fence also serves RHQ4's, which a counter read that reports an
observation issues before the observation returns. The record, the
fences and the loads are written over `sparkles.base.sync`'s platform
policy ([RHQ14](./submission.md#_1-queues-and-submissions)). The reader **must** apply the bound before RHQ14's raise of
the maximum of attempted observations
([RHQ14](./submission.md#_1-queues-and-submissions)), so a value the bound
rejects raises nothing. A counter read or a `vkWaitSemaphores` that fails
**must** be mapped as RHQ14 maps a native result, and the call returns that
result, `waitIdle` what RHQ6 says if it is a loss. A present fence has
no counter: its signal replaces only a wait for it in the presenter's
release ([RHW9](./presentation.md#requirements)).

_Rationale:_ Vulkan lets `vkWaitSemaphores` return `VK_SUCCESS` because
the device was lost, and mapped memory of a lost device then holds
undefined contents, so a success alone would certify bytes the GPU never
wrote; `vkDeviceWaitIdle` may return `VK_SUCCESS` on a lost device too. No
driver has been seen doing so, and none can be provoked to here
([RHI-D81](./decisions.md#rhi-d81-a-successful-native-wait-is-confirmed-by-the-counter)).
D3D12 documents that a removed device's fences read `UINT64_MAX`; whether
any Vulkan driver reads a counter above every submitted value after a loss
is a hypothesis, and the check costs one comparison per read and one store per
`submit`. The bound is recorded before the native call and loaded after
the counter, the two orders opposite on purpose: loaded first, it lost a
healthy device in up to about one query in a thousand, on each driver tried
([RHI-D85](./decisions.md#rhi-d85-the-bound-is-loaded-after-the-counter)).
On an Apple M4 Max, loaded after the counter but without the reader's
fence, it still lost a healthy device in 902 of 139,509,681 reads of a CPU
litmus test, and in none of 225,400,733 with both fences, which experiment
P8 repeats over `sparkles.base.sync`'s platform policy
([`p8-counter-bound`](../../research/rhi/experiments/p8-counter-bound/README.md)); the reader's fence costs no instruction on x86-64 and
one `dmb ishld` on AArch64, and the writer's, once per `submit`, was not
measured ([RHI-D87](./decisions.md#rhi-d87-fences-order-the-bound-against-the-driver)).

## 2. Vulkan with emulated heaps

**RHB3: Selection.** Device creation **must** select the heap path when
every predicate of RHB1 holds, whether or not those of RHB16 hold too, the
emulated path when only every predicate of RHB16 holds, and otherwise fail with `unsupported`, naming to the
diagnostic callback every predicate of both paths the best candidate
misses (RHG6). A test configuration **may** force the emulated path on a
device that meets both. The host API **must not** change with the path; the
capability record **must** name it, and PSOs **must** be created from
binaries that meet the emulated-path interface
([RHP9](./pipelines.md#_1-shader-binaries)).

**RHB16: The emulated path's requirements.** The emulated path **must**
require Vulkan 1.4 with the features `bufferDeviceAddress`,
`scalarBlockLayout`, `timelineSemaphore`, `synchronization2`,
`dynamicRendering`, `maintenance4`, `maintenance5`, `multiDrawIndirect`,
`drawIndirectFirstInstance`, `independentBlend`, `fragmentStoresAndAtomics`,
`vertexPipelineStoresAndAtomics`, `shaderStorageImageReadWithoutFormat`,
`shaderStorageImageWriteWithoutFormat`, `shaderInt64`, `runtimeDescriptorArray`,
`descriptorBindingPartiallyBound`,
`descriptorBindingUpdateUnusedWhilePending`, the update-after-bind features
for sampled images, storage images and samplers, and the non-uniform indexing features for sampled and storage
image arrays, and a device whose update-after-bind limits for sampled
images, storage images and samplers each hold the capability record's slot
capacity.

_Rationale:_ A device with neither heap extension but without non-uniform
indexing of storage images would otherwise select a path whose shaders it
cannot run. The set is bound in every pending command buffer, so
writing a slot that pending work does not read needs update-unused-while-pending
as well as update-after-bind, which covers only writes before submission.

**RHB4: Mapping.** All texture heaps **must** be ranges of one
descriptor-indexing set whose bindings are update-after-bind, partially
bound and update-unused-while-pending, and all sampler heaps ranges of
another binding in it, bound once per command buffer. Selecting a heap
**must** push its base slot; the root pointer **must** be pushed as a push
constant at offset 0, as RHP9 lays out. Copies,
index binds and indirect commands **must** resolve their GPU ranges to a
native buffer and offset. On both Vulkan paths, every GPU heap and texture
**must** be usable from every queue the device exposes without an
ownership transfer, by concurrent sharing across their queue families.

**RHB5: A device-wide slot budget.** Creating a descriptor heap that does not
fit in the set's remaining slots **must** fail and return null. The capability
record **must** report the set's capacity.

**RHB6: Heap isolation.** The backend **may** let an index past one heap read
another heap's slots; that is the programmer error of
[RHD7](./descriptors.md#requirements), which only the debug mode detects.

**RHB7: Live heap limit.** The backend **must** report its live-heap limit
under [RHM5](./memory.md#_1-gpu-heaps).

**RHB8: Meaningless masks.** `Access.descriptorRead` **may** be dropped
from barriers. The path offers neither `Stage.task` nor `Stage.mesh`, so
they lie outside every barrier's effective stages
([commands section 3](./commands.md#_3-stages-and-access-kinds)): the
backend **must** compute those stages, and the access kinds they leave
valid, as the debug mode does, before widening and intersection, and lower
an empty set as naming no stage; it **must not** keep a stage the device or
the queue does not offer, nor an access kind no remaining stage allows, nor
compute a chain from the stages as named. Mesh shading **must** be reported absent, and a raster PSO with a mesh stage **must** fail with
`unsupported` ([RHP5](./pipelines.md#_2-pipeline-state)).

**RHB9: One descriptor lock.** Descriptor writes and copies **may**
serialize on one device-wide lock, because the set they update is shared.
Everything the backend keeps per slot, the native views' reference counts
included, **must** change only under that lock or atomically
([RHD5](./descriptors.md#requirements)). No operation but descriptor writes,
copies and the destruction of what they keep **may** take it.

## 3. Metal 4

**RHB10: Platform requirements.** The backend **must** require Metal 4 and
an Apple GPU family that supports it.

**RHB11: Mapping.** GPU heaps **must** be placement heaps holding one buffer
each, whose GPU address is the heap's, in one residency set that the device's
queue uses. The root **must** be argument-table slot 0, the texture heap's
base
resource identifier slot 1 and the sampler heap slot 2. Texture descriptor
heaps **must** be texture view pools whose resource identifiers are
contiguous. Timelines **must** be shared events, and the queue **must** have a
completion event of its own, which it signals after every operation admitted
to it, commits, event signals, and drawable waits and signals
([RHW4](./presentation.md#requirements)) alike.

**RHB20: One queue, and no wait that can expire.** The device **must** report
one queue, a general one (RHQ1), and the backend **must not** make a native
event wait on it, since a wait that times out on a Metal 4 command queue lets
the work behind it run
([RHI-D132](./decisions.md#rhi-d132-metal-has-one-queue-and-no-event-wait)).
Every point a legal wait names (RHQ3) is then one of two kinds:

- A value at or below the timeline's initial value: it covers no work, and the
  backend does nothing for it.
- Any greater one, reached or not: only this queue signals the timeline, so
  everything the wait covers is earlier work of this queue, and the backend
  orders it with a barrier.

The backend **must** drop the waits of the first kind before it decides
anything else. If none is left, it adds no barrier, and a submission with no
command buffers then only signals its point. If any is left, it **must**
commit, ahead of the submission's own command buffers, a command buffer of its
own holding one producer barrier from every stage `allCommands` names to every
one of them,
with full device visibility. That orders the earlier work before every command
of this submission and of every later one (RHS5). One such buffer serves all
of a submission's waits.

A submission with no command buffers and a wait of the second kind **must**
commit that buffer alone, so that its waits serve later submissions too; the
submission's point,
signalled after all the queue's earlier work is complete, then certifies what
the join waited for (RHQ2, RHQ4). The buffer **must** come from memory the
queue reserved at creation (RHG8).

Apple asks that an array given to one `commit` call, if it holds the segments
of a suspended pass, begin with one that only suspends, end with one that only
resumes and hold only segments that do both between them. The backend
**must** therefore commit the native command buffers that hold the segments of
one suspended pass ([RHC5](./commands.md#_1-recording)) in a call of their own,
and what comes before and after them, the barrier buffer included, in other
calls, all in submission order, under one taking of the queue's lock and each
with its own feedback (RHB17). A producer barrier reaches every later encoder
of the queue, so it orders a later call's work too. A submission with no
suspended pass **must** take at most one call. A backend that emulates
suspended passes
without the native options **may** commit everything in one call, the barrier
buffer first
([RHI-D140](./decisions.md#rhi-d140-waits-are-filtered-before-a-barrier-is-placed)).

Nothing else on this path **may** rest on a native event wait. The CPU's waits
for a point and in `waitIdle` are host calls that say whether the value was
reached, so one that expires is a `timeout` and proves nothing (RHQ4, RHB17).
A drawable's wait orders the window system against the queue, not one
submission against another, and Apple does not say whether it can expire: no
point, no release and no drain **may** depend on its having lasted, and none
does, since the event signals that follow it wait for the work itself.

**RHB12: Barriers.** A barrier **must** give the ordering and visibility of
[RHS1](./commands.md#_2-synchronization) for every pair of stages it names,
and for every chain RHS1 forms, across encoder boundaries, against earlier
submissions to its queue (RHS5), and for copy and host destinations too; a
timeline wait **must** give the reach and visibility RHS5 states, by the
barrier of RHB20. Metal
does not chain two barriers through a stage they share unless work in that
stage runs between them, so the backend **must** close the chains itself.
It **must** give the first barrier of each command buffer every stage
`allCommands` names, every stage but `host`, on both sides, and `host`
among its destination stages whether or not the barrier names it, with
full visibility: every device write made available and visible to every
device access and to the host, so that a chain that reaches the host
through the first barrier keeps its visibility. Metal's visibility
options name no host option, so the host's part **may** need nothing
native; the rule states what the chain promises. It
**must** widen the source stages of every later barrier by the source
stages, as already widened, of the barriers after the first that it chains
with, and give it the visibility of those barriers. The first barrier is a
native barrier on work: it already orders everything before it against
everything after it, so a later barrier **must not** absorb it, and takes no
source stage but those and its own, as RHB19 lowers them
([RHI-D84](./decisions.md#rhi-d84-later-barriers-skip-the-first-when-widening)).
How it gets the
rest (producer-side stage barriers, encoder ends) is its own.

_Rationale:_ Apple documents that a barrier orders work, not other
barriers, and that two barriers do not combine through a shared stage
unless work in that stage runs between them, so one native barrier per
call leaves chains RHS1 forms unordered
([RHI-D69](./decisions.md#rhi-d69-on-metal-the-backend-closes-barrier-chains)).
A chain can cross command buffers and submissions, and a command buffer
cannot know at recording what precedes it; a first barrier given only
every source stage fails with three barriers, and a model over four
stages and three barriers finds no ordered program the rules above leave
unguaranteed
([RHI-D77](./decisions.md#rhi-d77-the-first-barrier-of-a-command-buffer-takes-every-stage)).
Both the first barrier, which takes every stage, and the widening order
work RHS1 does not ask for: a cost in time, which R7 measures, never in
correctness. Later barriers do not take every source stage through the
first: a model of the rule lost no ordered pair or visibility, and left
337,125 later barriers with every source stage where absorbing the first
left 8,998,142
([RHI-D84](./decisions.md#rhi-d84-later-barriers-skip-the-first-when-widening)).
The first barrier of each command buffer still orders more than RHS1 asks.
With a `host` stage in the model, a dispatch, a first barrier from
`compute` to `transfer` and a later one from `transfer` to `host` lost
the host's visibility when the first barrier left `host` out: the
fourteenth independent round's `host_chain.d` lost 3,261 of 144,178
ordered host pairs and 778 of 37,604 visible ones, and none once the
first barrier's destination always took `host`, later barriers staying
narrow; whether an Apple GPU shows the difference is untested. No chain,
cross-submission barrier or wait's barrier has run on Metal; the hazard corpus
run
there gates the backend (R7).

**RHB13: Clip space.** The backend **must** mirror every viewport and set
the front face so that clip space, the front of every triangle and the pixel
results are those of [RHG13](./SPEC.md#_5-the-portable-profile). It **must
not** give Metal an empty scissor, whose meaning Apple documents nowhere: it
skips the draws recorded while the scissor is empty, and keeps every other
state set meanwhile.

**RHB21: Load and store operations of a part.** Metal's load and store actions
take no rectangle. Where a render area is smaller than an attachment, the backend
**must** load and store that attachment whole, whatever its operations, and
make a clear by a draw that covers the render area alone, ahead of the
program's first, with a pipeline made before recording. The state of RHG14
**must** hold after it. The loads and stores this adds are no accesses of the
program's, whose barriers are written for RHC3's, so the backend **must** make
its native barriers cover them where the program names `colorWrite` or
`depthStencilWrite` alone. A pass over the whole attachment **must** keep the
native actions. A depth-stencil state **must** have, from its creation
([RHP7](./pipelines.md#_2-pipeline-state)), what a pass without one of its
aspects needs, since Metal's validation refuses a test of an aspect the pass
lacks, which [RHC3](./commands.md#_1-recording) counts as switched off.

_Rationale:_ A partial pass costs a read and a write of the whole attachment,
which a clear or a discard of all of it avoids on a tile-based GPU, and one or
more draws for its clears
([RHI-D250](./decisions.md#rhi-d250-what-a-pass-does-to-its-attachments)). One
way to build it takes a pipeline with one output for each colour format,
prepared before recording and mapped to the attachment's slot, so that each
partial clear is one draw and no combination of formats is compiled. Those
draws belong to the first segment of a suspended pass alone, and whatever they
need that can fail comes before the wait for a drawable. No device has run it.

**RHB19: Copies and blits.** A blit **must** be drawn by a render pass of
the backend's own, with the positions of
[RHG11](./SPEC.md#_5-the-portable-profile) and the conversions of RHG12, since
Metal 4 has no scaled blit. It takes a draw for each slice, and between 3D
textures one for each depth plane of the destination, which samples the source
as a 3D texture at that plane's position in depth, so that a linear filter
weighs two planes. It stays a transfer command of the
contract: every native barrier that stands for a barrier naming `transfer`
**must** also name the render stages the backend's blits use, on that side,
and the compute PSO and the descriptor heaps bound before a blit **must**
still be bound after it ([RHC4](./commands.md#_1-recording)). A texture copy
between mip levels of different sizes **must** give RHG10's result. Apple's
page for the Metal 4 copy asks for levels of one size, and its page for the
older blit encoder's copy does not; where the native copy does not do it,
the backend copies through scratch memory the pool reserved (RHC11).

A copy between memory and a texture whose row pitch is legal by RHC7 but
above Metal's own limit, the block size times the largest width of the
texture's type, **must** be split into native copies that each stay within
it, and **must not** be refused, nor its data repacked or staged. One native
copy per row of blocks always does, since a row of the region never exceeds
the limit: each starts at the row's own memory offset, which is the copy's
plus the row's number times the pitch, and its native pitch is one row's
bytes. The slices of a copy whose slice pitch a native copy cannot take
**must** be split in the same way. A native copy records into the pool's
reservation like any other, so a copy of more rows than the reservation
holds poisons its command buffer (RHC11).

_Rationale:_ Apple caps `sourceBytesPerRow` and `destinationBytesPerRow`
([buffer to texture](<https://developer.apple.com/documentation/metal/mtl4computecommandencoder/copy(sourcebuffer:sourceoffset:sourcebytesperrow:sourcebytesperimage:sourcesize:destinationtexture:destinationslice:destinationlevel:destinationorigin:options:)>)),
and Vulkan allows a row pitch up to 2^31 − 1 bytes. Splitting keeps one limit
on every path
([RHI-D106](./decisions.md#rhi-d106-metal-splits-a-copy-whose-pitch-is-too-wide)).

Between 3D textures, a blit's draw for destination plane `j` of the region
attaches `depthPlane` `dstOffset.z + j`, and samples at the normalized depth
`(srcOffset.z + (j + 0.5) * srcExtent.z / dstExtent.z) / srcMipDepth`, the
divisor being the depth of the whole mip level and not the region's, with an
explicit level and clamped to the edge; x and y go the same way. A texture
copy between a 1D and a 2D texture takes one row: on the 1D side y is 0, and
the height and both depths are 1. Vulkan allows it with `maintenance5`, which
RHB1 and RHB16 require.

## 4. Choosing a backend and checking parity

**RHB17: The drain on each backend.** On Vulkan, `vkDeviceWaitIdle`
returning `VK_SUCCESS` or `VK_ERROR_DEVICE_LOST` on the lost device
**must** be what establishes the drain
([RHQ6](./submission.md#_2-device-loss)). With a presenter on the device it
covers an acquired image's semaphore only because
[RHW7](./presentation.md#requirements) has queue zero wait for it first, and
establishes nothing where RHW7 cannot tell whether a queue does. On
Metal, the drain **must** be
established only once the last operation admitted to the queue is proved
finished: a commit by its feedback, and an event signal or a drawable's wait
or signal outside any commit, such as a present's, by the queue's completion
event (RHB11) reaching a value signalled after it. The queue signals that
event itself, and no event wait stands before it (RHB20). A drawable wait
the window system never ends therefore keeps the drain from being established.
A device whose proof cannot be obtained **must** be quarantined (RHQ15).

_Rationale:_ Vulkan's rules for a lost device make the wait return and
report every object's pending and in-use state as finished, which is what
releasing objects needs; whether memory imported from the host is safe
from a device a hang left half reset is not settled by it, and is
[open question Q6](./decisions.md#q6-importing-caller-memory). Metal has no
device-wide wait, and reports the end of each commit but not of signals and
drawable waits made outside one, so counting commits alone can declare the
drain while one of those is still to run.

**RHB14: Build-time selection.** A build for macOS **must** select the Vulkan
backend by default until the Metal presenter has passed its run on a visible
session, as oracle 33 defines passing, and the Metal backend from then on
([RHI-D125](./decisions.md#rhi-d125-a-visible-run-gates-the-macos-default),
[RHI-D134](./decisions.md#rhi-d134-the-visible-run-has-to-pass)); a run that
fails or cannot tell leaves Vulkan the default;
either **may** be selected by configuration. Every other platform
builds the Vulkan backend.

**RHB15: Parity.** Every backend **must** pass the same acceptance suite:
the API's functional tests with readback, the hazard corpus (RHS7), and the
replay of recorded painter frames against the [reference
canvas](../../glossary.md#reference-canvas) on the same
GPU. A replayed frame **must** be identical to the reference, except that a
channel **may** differ by 1 in 255 in at most 8 pixels of a frame when the
painter and the reference run different native APIs over the same GPU, or
shaders from different compilers (Slang and `sparkles:shaders`) whose
rounding differs. The functional tests' integer and byte results **must** be
exact, and their converted, blended and filtered ones within
[RHG12](./SPEC.md#_5-the-portable-profile)'s tolerance. The recorded frames,
the reference images, their format and colour
space **must** be fixed by hash before a replay is compared, and a frame the
replay omits fails.

_Rationale:_ On Metal against MoltenVK, 8 of 178 frames differed by 1 in at
most 5 pixels. On lavapipe, one pixel of one frame differed by 1 between the
painter's Slang shaders and the reference's D-compiled ones. A bound on the
count keeps a systematic error, which touches thousands of pixels, out of the
tolerance.
