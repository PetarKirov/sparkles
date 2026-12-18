---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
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
`VK_KHR_shader_untyped_pointers`, and the features `bufferDeviceAddress`,
`scalarBlockLayout`, `timelineSemaphore`, `synchronization2`,
`dynamicRendering`, `maintenance4` and `maintenance5`. It **must** use
`VK_KHR_unified_image_layouts` where offered, and the general layout
otherwise.

**RHB2: Mapping.** The root **must** be pushed as an 8-byte push address per
draw or dispatch. Texture and sampler descriptor heaps **must** be ranges of
the device's resource and sampler heaps. Copies, index binds and indirect
commands **must** be device-address commands.

## 2. Vulkan with emulated heaps

**RHB3: Selection.** On a Vulkan 1.4 device without `VK_EXT_descriptor_heap`
or `VK_KHR_device_address_commands`, device creation **must** select the
emulated path, with no change to the host API. The capability record **must**
name the path, and PSOs **must** be created from binaries that meet the
emulated-path interface ([RHP9](./pipelines.md#_1-shader-binaries)).

**RHB4: Mapping.** All texture heaps **must** be ranges of one
update-after-bind descriptor-indexing set, and all sampler heaps ranges of
another binding in it, bound once per command buffer. Selecting a heap
**must** push its base slot; the root pointer **must** be pushed as a push
constant at offset 0, as RHP9 lays out. Copies,
index binds and indirect commands **must** resolve their GPU ranges to a
native buffer and offset.

**RHB5: A device-wide slot budget.** Creating a descriptor heap that does not
fit in the set's remaining slots **must** fail and return null. The capability
record **must** report the set's capacity.

**RHB6: Heap isolation.** The backend **may** let an index past one heap read
another heap's slots; that is the programmer error of
[RHD7](./descriptors.md#requirements), which only the debug mode detects.

**RHB7: Live heap limit.** The backend **must** report its live-heap limit
under [RHM5](./memory.md#_1-gpu-heaps).

**RHB8: Meaningless masks.** `Access.descriptorRead`, `Stage.task` and
`Stage.mesh` **may** be dropped from barriers, and mesh shading **must** be
reported absent.

**RHB9: One descriptor lock.** Descriptor writes **may** serialize on one
device-wide lock, because the set they update is shared. No other operation
**may** take it.

## 3. Metal 4

**RHB10: Platform requirements.** The backend **must** require Metal 4 and
an Apple GPU family that supports it.

**RHB11: Mapping.** GPU heaps **must** be placement heaps holding one buffer
each, whose GPU address is the heap's, in one residency set that every queue
uses. The root **must** be argument-table slot 0, the texture heap's base
resource identifier slot 1 and the sampler heap slot 2. Texture descriptor
heaps **must** be texture view pools whose resource identifiers are
contiguous. Timelines **must** be shared events.

**RHB12: Barriers.** A barrier **must** be a producer-side stage barrier on
the compute encoder; its destination access mask **may** be ignored, since
Metal has no consumer-side invalidation.

**RHB13: Clip space.** The backend **must** mirror every viewport so that
clip space and pixel results match the Vulkan backends'.

## 4. Choosing a backend and checking parity

**RHB14: Build-time selection.** A build for macOS **must** select the Metal
backend by default if that backend provides a presenter
([Q8](./decisions.md#q8-presenting-on-metal-4)), and the Vulkan backend
otherwise; either **may** be selected by configuration. Every other platform
builds the Vulkan backend.

**RHB15: Parity.** Every backend **must** pass the same acceptance suite:
the API's functional tests with readback, the hazard corpus (RHS7), and the
replay of recorded painter frames against the [reference
canvas](../../glossary.md#reference-canvas) on the same
GPU. A replayed frame **must** be identical to the reference, except that a
channel **may** differ by 1 in 255 in at most 8 pixels of a frame when the
painter and the reference run different native APIs over the same GPU, or
shaders from different compilers (Slang and `sparkles:shaders`) whose
rounding differs.

_Rationale:_ On Metal against MoltenVK, 8 of 178 frames differed by 1 in at
most 5 pixels. On lavapipe, one pixel of one frame differed by 1 between the
painter's Slang shaders and the reference's D-compiled ones. A bound on the
count keeps a systematic error, which touches thousands of pixels, out of the
tolerance.
