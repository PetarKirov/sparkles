# NRI — NVIDIA Render Interface (C/C++)

NVIDIA's thin, explicit cross-API layer — one C-compatible interface over D3D12, Vulkan, D3D11, WebGPU and Metal 4 that keeps the modern APIs' barriers, descriptor pools and memory binding visible, and the clearest data point in this survey for "unify D3D12 and Vulkan, hide nothing".

| Field             | Value                                                                                                                                                                         |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C++ implementation; public interface compiles as C or C++ (`NRI_FORCE_C`, [`NRIDescs.h`][descs-h])                                                                            |
| License           | MIT                                                                                                                                                                           |
| Repository        | [NVIDIA-RTX/NRI][repo] (formerly under `NVIDIAGameWorks`; repository created 2021-09-27) · samples in [NVIDIA-RTX/NRISamples][samples-repo]                                   |
| Documentation     | In-header comments ([`NRI.h`][nri-h], [`NRIDescs.h`][descs-h]) · [README][readme] · [GitHub releases][releases] (the changelog)                                               |
| Key authors       | NVIDIA DevTech; GitHub user `dzhdanNV` authored 1,204 commits per the contributors API (2026-12-11), far ahead of anyone else; external contributors are credited per release |
| Category          | `thin cross-API layer` ([tiers][c-tiers])                                                                                                                                     |
| Backends          | D3D12, Vulkan 1.2–1.4, D3D11, WebGPU (via `wgpu-native`, experimental), Metal 4 (native, via `metal-cpp`), Metal via MoltenVK, `NONE` (dummy), plus a Validation wrapper      |
| Hardware floor    | Vulkan 1.2 + `VK_KHR_synchronization2`; D3D11 feature level 11.0; D3D12 feature level 11.0 with Windows SDK 10.0.20348; Metal 4 needs macOS/iOS 26                            |
| Revision surveyed | [`b42df21708d398399bf080ba990813fd95a6128a`][repo] (2026-12-07, `NRI_VERSION 192`, "12 November 2026"); samples at `c9f1acca38570b1a00ae54f06b4074565eb447ac` (2026-12-07)    |

> [!NOTE]
> NRI and [NVRHI](./nvrhi.md) are both NVIDIA's, both MIT, and both cover D3D12 and Vulkan, but they
> sit at opposite ends of the [abstraction tiers][c-tiers]: NRI's README states explicitly that
> automatic barriers are a _non-goal_, NVRHI's lists them as its first feature. The two are best read
> as a pair; [Key design decisions](#key-design-decisions-and-trade-offs) compares them directly.

---

## Overview

### What it solves

Porting a renderer between D3D12 and Vulkan means mapping two explicit APIs whose concepts are
nearly but not exactly aligned: root signatures vs pipeline layouts, descriptor heaps vs descriptor
pools, enhanced barriers vs `VkDependencyInfo`, committed/placed resources vs `vkBindBufferMemory`.
NRI is that mapping, made once, without inventing new entities. Its own entity table maps every NRI
object 1:1 onto a native one — `CommandBuffer` → `ID3D12CommandList`/`VkCommandBuffer`, `Fence` →
`ID3D12Fence`/timeline `VkSemaphore`, `PipelineLayout` → `ID3D12RootSignature`/`VkPipelineLayout`,
`DescriptorPool` → `ID3D12DescriptorHeap`/`VkDescriptorPool` ([README "ENTITIES"][readme]). Where an
API lacks an entity, the cell reads "N/A" and NRI emulates (D3D11 command buffers, D3D12 descriptor
sets) instead of growing a new abstraction.

The second job is **middleware portability**: NVIDIA's own denoiser integration (NRD) is built on
NRI so one integration layer serves every API ([README "WHY NRI?"][readme]), and the header is
written to be console-friendly — the README says NVN, AGC and D3D12.x backends "are possible" but
are maintained privately, if at all.

### Design philosophy

The header opens with a manifesto whose first goal is a direct statement of tier:

> _"Goals: - a Graphics API, not RHI! - generalization and unification of D3D12 and VK - explicitness
> (providing access to low-level features of modern GAPIs) … Non-goals: - exposing entities not
> existing in GAPIs - high-level (D3D11-like) abstraction - hidden management of any kind (except for
> some high-level extensions where it's desired) - automatic barriers (better handled in a
> higher-level abstraction)"_ ([`Include/NRI.h`][nri-h-goals])

The README positions NRI explicitly against its sibling, with a CPU-cost claim:

> _"There is NVRHI, which offers a higher-level abstraction with optional automatic barriers and
> automatic resource lifetime management … In our measured workloads, NVRHI (`2e21b39`, 2026.10.27)
> was 3–8× slower on the CPU than NRI."_ ([README][readme])

That number is the authors' own, with no published methodology or workload list; treat it as a
vendor claim, not a measurement this survey could reproduce (see [Overhead](#overhead)).

The "hidden management" carve-out is real and deliberate: _extensions_ (`NRIStreamer`, `NRIHelper`,
`NRIImgui`, `NRIUpscaler`) may manage things; the _core_ may not. That layering — explicit core,
optional convenience modules over it — is the design's most transferable idea.

---

## How it works

The public surface is three core headers plus opt-in extension headers, all under
[`Include/`][include-dir]:

| Header                      | Lines | Contents                                                                                                                                                       |
| --------------------------- | ----: | -------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| [`NRI.h`][nri-h]            |   294 | `nriGetInterface`, annotations, the `CoreInterface` function table (118 entries)                                                                               |
| [`NRIDescs.h`][descs-h]     | 2,444 | every enum, bitmask and descriptor struct; `DeviceDesc` capability tree                                                                                        |
| [`NRIMacro.h`][macro-h]     |   361 | the C/C++ dual-mode macros (`NriStruct`, `NriBits`, `NriRef`, `NriPtr` …)                                                                                      |
| `Extensions/*.h` (15 files) | 2,874 | `DeviceCreation`, `Helper`, `Streamer`, `SwapChain`, `DescriptorHeap`, `RayTracing`, `MeshShader`, `LowLatency`, `Upscaler`, `Video`, `Imgui`, four `Wrapper*` |

(Counted with `wc -l Include/*.h Include/Extensions/*.h` at the surveyed revision; 5,973 lines in
total, of which `NRIVideo.h` alone is 1,015.)

**Function tables, not free functions.** After `nriCreateDevice`, the application asks for each
interface it wants by name and size; the implementation hashes the name and fills a struct of
function pointers if the size matches ([`Source/Creation/Creation.cpp`][creation-cpp]):

```cpp
// From NRISamples Triangle.cpp (device setup)
NRI_ABORT_ON_FAILURE(nri::nriCreateDevice(deviceCreationDesc, m_Device));
NRI_ABORT_ON_FAILURE(nri::nriGetInterface(*m_Device, NRI_INTERFACE(nri::CoreInterface), (nri::CoreInterface*)&NRI));
NRI_ABORT_ON_FAILURE(nri::nriGetInterface(*m_Device, NRI_INTERFACE(nri::HelperInterface), (nri::HelperInterface*)&NRI));
NRI_ABORT_ON_FAILURE(nri::nriGetInterface(*m_Device, NRI_INTERFACE(nri::StreamerInterface), (nri::StreamerInterface*)&NRI));
NRI_ABORT_ON_FAILURE(nri::nriGetInterface(*m_Device, NRI_INTERFACE(nri::SwapChainInterface), (nri::SwapChainInterface*)&NRI));
```

The size check doubles as an ABI version check (a mismatched header fails `INVALID_ARGUMENT`), and
because the tables are per device, the Validation backend can substitute its own table
transparently. Every call is therefore one indirect call through a pointer the application holds —
the same shape as a Vulkan device dispatch table.

**A frame**, abridged from the [`Triangle` sample][triangle] (`RenderFrame`): the app writes its
own barriers, including the swap-chain image's layout transitions, and submits with explicit fences.

```cpp
NRI.BeginCommandBuffer(*commandBuffer, m_DescriptorPool);
{
    nri::TextureBarrierDesc textureBarriers = {};
    textureBarriers.texture = swapChainTexture.texture;
    textureBarriers.after = {nri::AccessBits::COLOR_ATTACHMENT, nri::Layout::COLOR_ATTACHMENT};

    nri::BarrierDesc barrierDesc = {};
    barrierDesc.textureNum = 1;
    barrierDesc.textures = &textureBarriers;
    NRI.CmdBarrier(*commandBuffer, barrierDesc);

    NRI.CmdBeginRendering(*commandBuffer, renderingDesc);
    {
        NRI.CmdSetPipelineLayout(*commandBuffer, nri::BindPoint::GRAPHICS, *m_PipelineLayout);
        NRI.CmdSetPipeline(*commandBuffer, *m_Pipeline);
        nri::SetRootConstantsDesc rootConstants = {0, &m_Transparency, 4};
        NRI.CmdSetRootConstants(*commandBuffer, rootConstants);
        NRI.CmdSetIndexBuffer(*commandBuffer, *m_GeometryBuffer, 0, nri::IndexType::UINT16);
        NRI.CmdSetVertexBuffers(*commandBuffer, 0, &vertexBufferDesc, 1);
        nri::SetDescriptorSetDesc descriptorSet0 = {0, queuedFrame.constantBufferDescriptorSet};
        NRI.CmdSetDescriptorSet(*commandBuffer, descriptorSet0);
        // … viewports, scissors …
        NRI.CmdDrawIndexed(*commandBuffer, {3, 1, 0, 0, 0});
    }
    NRI.CmdEndRendering(*commandBuffer);

    textureBarriers.before = textureBarriers.after;
    textureBarriers.after = {nri::AccessBits::NONE, nri::Layout::PRESENT, nri::StageBits::NONE};
    NRI.CmdBarrier(*commandBuffer, barrierDesc);
}
NRI.EndCommandBuffer(*commandBuffer);
// QueueSubmit with waitFences = {acquireSemaphore}, signalFences = {releaseSemaphore};
// QueuePresent(swapChain, releaseSemaphore, presentId); a second QueueSubmit signals the frame fence.
```

The implementation is a backend directory per API under [`Source/`][source-dir] (Vulkan ≈19.3k
lines, D3D12 ≈14.5k, Metal ≈11.5k, Validation ≈9.3k, WGPU ≈8.2k, D3D11 ≈7.7k, counted with
`cat Source/<backend>/* | wc -l`), plus `Shared/` for the extension implementations that are written
once against the core interface (Streamer, Helper, Imgui, Upscaler).

---

## Resources and memory

NRI offers **both** native allocation styles side by side in the core table
([`NRI.h` "Resources and memory"][nri-h-memory]):

- **Vulkan style** — `CreateBuffer`/`CreateTexture` produce unbacked resources;
  `GetBufferMemoryDesc` returns size, alignment, a `MemoryType` and `mustBeDedicated`;
  `AllocateMemory` + `BindBufferMemory`/`BindTextureMemory` back them. `NRIHelper`'s
  `CalculateAllocationNumber`/`AllocateAndBindMemory` pack a group of resources into 256 MiB chunks
  by default ([`NRIHelper.h`][helper-h]).
- **D3D12 style** — `GetBufferMemoryDesc2` (needs `VK_KHR_maintenance4` on Vulkan) queries
  requirements from a _description_, then `CreateCommittedBuffer`/`CreateCommittedTexture` or
  `CreatePlacedBuffer`/`CreatePlacedTexture` into a `Memory` (= `ID3D12Heap`/`VkDeviceMemory`/
  `MTL::Heap`). Placed creation accepts the pseudo-heap macros `NriDeviceHeap`,
  `NriDeviceUploadHeap`, `NriHostUploadHeap`, `NriHostReadbackHeap` in place of `(memory, offset)`,
  which route the allocation through **AMD's [Vulkan Memory Allocator][vma] / [D3D12 Memory
  Allocator][d3d12ma]** implicitly ([`NRIDescs.h`][descs-h-heaps]).

Suballocation is therefore the application's job by default and VMA/D3D12MA's on request; aliasing
falls out of placing two resources at overlapping offsets (the `MemoryAliasing` sample). Memory
locations are four abstract classes — `DEVICE`, `DEVICE_UPLOAD`, `HOST_UPLOAD`, `HOST_READBACK` —
where `DEVICE_UPLOAD` is the [ReBAR][c-upload] heap with a _"soft fallback to `HOST_UPLOAD` if
`deviceUploadHeapSize = 0`"_ ([`NRIDescs.h`][descs-h-memloc]).

**Mapping** is persistent on D3D12 and Vulkan; `MapBuffer`/`UnmapBuffer` exist for D3D11, which has
no persistent mapping ([`NRI.h` "Host address"][nri-h-host]). **GPU pointers** arrived late and
stay secondary: `GetBufferDeviceAddress` was added in `v178` (2026-02-27, [release notes][rel-178])
and returns 0 where unsupported; shaders still reach buffers through descriptors or root
descriptors, never through a pointer-typed root argument (contrast [GPU pointers][c-gpu-ptr]).

**Upload paths** are layered:

| Path                                       | Mechanism                                                                                                                |
| ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------ |
| Mapped upload / ReBAR buffer               | `MemoryLocation::DEVICE_UPLOAD` or `HOST_UPLOAD` + `MapBuffer`                                                           |
| `CmdUploadBufferToTexture`                 | explicit staging copy in a command buffer                                                                                |
| `UploadHostMemoryToTexture` (core, `v191`) | synchronous host copy for `HOST_TRANSFER` textures (`VK_EXT_host_image_copy` on Vulkan)                                  |
| `HelperInterface::UploadData`              | one-shot initial population of whole textures/buffers, ending in a caller-specified `after` state — "not for streaming!" |
| `NRIStreamer`                              | per-frame ring buffers for constants, dynamic geometry and batched copies ([`NRIStreamer.h`][streamer-h])                |

The Streamer is the convenience layer NRI's core refuses to be: a statically sized constant ring
(`StreamConstantData` returns an offset into `GetStreamerConstantBuffer`), a growable dynamic ring
(`StreamBufferData`/`StreamTextureData`), copy _batches_ recorded once with `CmdCopyStreamedData`,
and `EndStreamerFrame` to retire a frame. It still does not place barriers: destinations _"must be in
`COPY_DESTINATION` state"_ ([`NRIStreamer.h`][streamer-h]).

---

## Binding model

NRI's core binding model is **D3D12's root signature spelled in Vulkan's vocabulary**. A
`PipelineLayoutDesc` holds root constants (push constants), root descriptors (push descriptors), root
samplers (static samplers) and descriptor sets; each set is a list of `DescriptorRangeDesc`s keyed by
HLSL register and space ([`NRIDescs.h` "Pipeline layout and descriptors management"][descs-h-layout]):

> _"All indices are local in the currently bound pipeline layout. Pipeline layout example:
> RootConstantDesc #0 … RootDescriptorDesc #0 … RootSamplerDesc #0 … Descriptor set #0 Descriptor
> range #0 Descriptor num N"_ ([`NRIDescs.h`][descs-h-layout])

At draw time the [root arguments][c-root] are `CmdSetRootConstants`, `CmdSetRootDescriptor` and
`CmdSetDescriptorSet`, after `CmdSetPipelineLayout`. Descriptors are first-class objects
(`CreateTextureView`, `CreateBufferView`, `CreateSampler` all return `Descriptor*`) that are copied
into sets with `UpdateDescriptorRanges`/`CopyDescriptorRanges`. `DescriptorSet`s are allocated from a
`DescriptorPool` (= a shader-visible `ID3D12DescriptorHeap` on D3D12) and are _"a tiny struct
(`<=` 48 bytes)"_ that never needs destroying ([`NRI.h`][nri-h-descsets]). Shaders use
[`NRI.hlsl`][nri-hlsl] macros (`NRI_RESOURCE(Texture2D<float4>, gTexture, t, 0, 0)`,
`NRI_ROOT_CONSTANTS(...)`) so one HLSL source compiles to DXBC, DXIL and SPIR-V with matching
bindings; on Vulkan, `VKBindingOffsets` shifts the `s/t/b/u` register namespaces apart, mirroring
DXC's `-fvk-*-shift` options ([`NRIDeviceCreation.h`][devcreate-h]).

[**Bindless**][c-bindless] has three tiers, each a later addition:

1. **Unbounded arrays** — `DescriptorRangeBits::VARIABLE_SIZED_ARRAY | PARTIALLY_BOUND |
ALLOW_UPDATE_AFTER_SET` on a range (`v170`, 2025-06-02, added update-after-set).
2. **"Descriptor pool" direct indexing** — a range of `MUTABLE` descriptors plus the
   `RESOURCE_HEAP_DIRECTLY_INDEXED`/`SAMPLER_HEAP_DIRECTLY_INDEXED` layout flags lets HLSL SM 6.6
   `ResourceDescriptorHeap[i]` index the pool; on Vulkan, through `VK_EXT_mutable_descriptor_type`
   and DXC's `-fvk-bind-resource-heap` ([`NRIDescs.h`][descs-h-layout]; `v176`–`v177`).
3. **`NRIDescriptorHeap`** (`v191`, 2026-10-30) — a _"layout-free directly indexed descriptor
   heap"_: `CreateDescriptorHeap({resourceDescriptorNum, samplerDescriptorNum})`,
   `WriteResourceDescriptors`/`WriteSamplerDescriptors` by index, `CmdSetDescriptorHeap`, and _no
   descriptor sets at all_; root constants, root descriptors and root samplers still come from the
   pipeline layout ([`NRIDescriptorHeap.h`][heap-h]). On Vulkan it requires the new
   [`VK_EXT_descriptor_heap`][vk-desc-heap] (which `vk.xml` marks as deprecating
   `VK_EXT_descriptor_buffer`) plus `shaderUntypedPointers` and buffer device address
   ([`Source/VK/DeviceVK.hpp`][devicevk-heap]).

The third tier is the closest any surveyed RHI comes to [No Graphics API][nga]'s global texture heap,
and the residual differences are instructive. NGA's heap is ordinary GPU memory the application
writes 256-bit descriptors into; NRI's heap is an opaque object written through `Descriptor` handles
(view objects still exist), and _"GPU-side updates are not supported because D3D12 has no equivalent
functionality"_ ([`NRIDescriptorHeap.h`][heap-h]). NRI stays one step short of NGA because D3D12 is
one of its two anchor APIs.

---

## Pipelines and shaders

Pipelines are full PSOs: `GraphicsPipelineDesc` carries the pipeline layout, vertex input, input
assembly, rasterization, multisample, output-merger (attachment formats and blend) state and the
shader stages ([`NRIDescs.h` "Pipelines"][descs-h-pipelines]); there are no render-pass objects to
match against because rendering is always dynamic (`CmdBeginRendering` with a `RenderingDesc` of
load/store ops and resolves, `v177`). [Dynamic state][c-dynamic] is limited to viewports, scissors,
stencil reference, depth bounds, blend constants, sample locations, shading rate, depth bias and the
vertex stride (`VertexBufferDesc::stride`, moved there in `v170`). The
[PSO permutation problem][c-pso] is therefore the application's.

A `PipelineCache` (added `v180`, 2026-06-22) persists PSO blobs across runs, with
`FAIL_ON_CACHE_MISS` for "never compile on the hot path" policies and an `OUT_OF_DATE` result on
stale data. `ComputePipelineDesc::waveLaneNum` requests a subgroup size on Vulkan.

**Shaders are bytecode in, no compiler inside.** `ShaderDesc` takes a stage, a blob and an entry
point; the device reports which formats it accepts — `shaderBytecodeDXBC`, `DXIL`, `SPIRV`, `WGSL`,
`METALLIB` ([`NRIDescs.h`][descs-h-bytecode]). The intended pipeline is HLSL + `NRI.hlsl` compiled
offline by NVIDIA's [ShaderMake][shadermake] to DXBC/DXIL/SPIR-V and, for Metal 4, either native
`.metallib` or DXIL converted by Apple's Metal Shader Converter ([README][readme]); `NRI.hlsl`
also supports Slang (`v176`). There is no reflection API: the pipeline layout is authored by hand
and must match the shader's registers (see [shader cross-compilation][c-xcomp] and
[`../shading-languages/dxc.md`][sl-dxc]).

---

## Synchronization

NRI is fully explicit: **barriers, layouts, queue ownership and fences are the application's**. The
barrier vocabulary is [D3D12 Enhanced Barriers][d3d12-eb] — access bits, stage bits and (for
textures) a layout on each side:

> _"A barrier consists of two phases: - before (source scope, 1st synchronization scope): -
> "AccessBits" corresponding with any relevant resource usage since the preceding barrier … -
> "StagesBits" of all preceding GPU work that must be completed before executing the barrier … -
> "Layout" for textures"_ ([`NRIDescs.h`][descs-h-barriers])

`CmdBarrier` takes one `BarrierDesc` holding three arrays — `GlobalBarrierDesc` (memory barriers,
no resource), `BufferBarrierDesc` and `TextureBarrierDesc` (with mip/layer/plane ranges and optional
`srcQueue`/`dstQueue` for ownership hand-offs) ([`NRIDescs.h`][descs-h-barrierdesc]). So NRI
supports **both** sides of the [resource-list vs global][c-barriers] debate: a renderer may issue only
global barriers plus texture layout transitions, which is exactly the shape No Graphics API argues
for, or name every resource as D3D12/Vulkan allow.

How each backend lowers the same `BarrierDesc` is the most informative part of the codebase:

| Backend | Lowering of `CmdBarrier`                                                                                                                                                                                                                        |
| ------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Vulkan  | one `vkCmdPipelineBarrier2` with memory/buffer/image barriers ([`CommandBufferVK.hpp`][cbvk])                                                                                                                                                   |
| D3D12   | `ID3D12GraphicsCommandList7::Barrier` (enhanced) or, with `disableD3D12EnhancedBarriers`/old runtimes, legacy `ResourceBarrier` via `D3D12_RESOURCE_STATES` derived from the access bits ([`CommandBufferD3D12.hpp`][cbd3d12])                  |
| Metal 4 | **resource lists discarded**: before/after stages of every entry are OR-ed into one `barrierAfterQueueStages`/`barrierAfterEncoderStages` call, with device visibility only if any `before` access writes ([`CommandBufferMetal.hpp`][cbmetal]) |
| D3D11   | only `STORAGE`→`STORAGE` (UAV-to-UAV) entries matter; NRI runs every command buffer inside NVAPI/AGS "UAV overlap" and turns such a barrier into an overlap end/begin ([`CommandBufferD3D11.hpp`][cbd3d11])                                     |
| WebGPU  | no-op: _"WebGPU owns resource-state tracking. This no-op is usually correct, but pass boundaries/copy ordering still matter."_ ([`CommandBufferWGPU.hpp`][cbwgpu])                                                                              |

The Metal 4 row is direct, shipped evidence for the [NGA][nga] position: on a modern API that
offers stage-to-stage barriers, NRI's per-resource information is _dead data_ — the backend
collapses it into NGA's `gpuBarrier(before, after, hazards)` shape. The Vulkan and D3D12 rows show
the opposite cost: a portable API must still carry layouts for hardware/drivers where they matter.
NRI's own comments say where: `Layout::GENERAL` _"may be suboptimal if
`features.unifiedTextureLayouts` is not supported"_, and `SharingMode::EXCLUSIVE` exists because on
Vulkan it _"may preserve attachment compression"_ ([`NRIDescs.h`][descs-h-sharing]). NRI reads
`VK_KHR_unified_image_layouts` ([`DeviceVK.hpp`][devicevk]) but cannot drop the
[layout][c-layouts] parameter while D3D12 enhanced barriers and pre-2025 Vulkan drivers need it.

**Fences** are timeline objects everywhere (`ID3D12Fence`, timeline `VkSemaphore`, `MTL::SharedEvent`,
`ID3D11Fence`): `QueueSubmitDesc` carries wait and signal `FenceSubmitDesc {fence, value, stages}`
arrays, and `Wait(fence, value)` blocks the host ([`NRIDescs.h`][descs-h-submit]) — the
[timeline-semaphore][c-timeline] model NGA also adopts. Swap-chain acquire/release semaphores are
fences created with the special `SWAPCHAIN_SEMAPHORE` initial value (binary semaphores on Vulkan).
There is **no render graph and no automatic tracking**; NRI's position is that both belong one layer
up.

---

## Commands and submission

Command recording follows D3D12: a `CommandAllocator` per queue (and per thread / frame in flight),
`CommandBuffer`s created from it, `BeginCommandBuffer`/`EndCommandBuffer`, `ResetCommandAllocator`
to recycle — persistent objects, not NGA's [transient command buffers][c-transient]. The thread
model is written into the header: _"Create\* - thread safe; Destroy\* - not thread safe (because of
VK); Cmd\* - not thread safe"_ ([`NRI.h`][nri-h-goals]), so parallel recording is one command buffer
per thread.

Queues are pre-created at device creation (`QueueFamilyDesc` lists graphics/compute/copy queues and
priorities) and fetched with `GetQueue`; cross-queue ordering is fences. Resource sharing across
queues defaults to `CONCURRENT` so no ownership transfers are needed; the header documents exactly
when Vulkan needs `EXCLUSIVE` and a hand-off ([`NRI.h` `GetQueue`][nri-h]).

**GPU-driven work**: `CmdDrawIndirect`/`CmdDrawIndexedIndirect` take a count buffer
(`drawNum = min(drawNum, countBuffer[...])`), `CmdDispatchIndirect`, `CmdDrawMeshTasksIndirect` in
`NRIMeshShader`, `CmdDispatchRaysIndirect` in `NRIRayTracing`. D3D12 lacks `SV_BaseVertex`-style
draw parameters for indirect draws; NRI emulates them with a modified command signature when the
layout sets `ENABLE_DRAW_PARAMETERS_EMULATION` (`NRI_BASE_VERTEX`, `NRI_DRAW_ID` in
[`NRI.hlsl`][nri-hlsl]). There is no multi-draw indirect with per-draw root data, work graphs or
indirect pipeline selection.

**D3D11 emulation**: D3D11 has no command buffers. NRI records into a deferred context by default
and, when deferred contexts are unsupported or `enableD3D11CommandBufferEmulation` is set, into its
own push buffer that is replayed on the immediate context at submit (`CommandBufferEmuD3D11`, a
`Vector<uint32_t>` "push buffer", [`CommandBufferEmuD3D11.h`][cbemu]). `EndCommandBuffer` is where
_"D3D11 performs state tracking and resets it"_ ([`NRI.h`][nri-h]).

---

## Presentation and device lifecycle

Presentation is an extension, `NRISwapChain` ([`NRISwapChain.h`][swapchain-h]): a `Window` union
(Win32 `HWND`, X11, Wayland `wl_display`/`wl_surface`, `CAMetalLayer`, `ANativeWindow`), HDR formats
named by colour space and transfer function (`BT709_G22_8BIT`, `BT2020_G2084_10BIT` …), and flags
for `VSYNC`, `WAITABLE`, `ALLOW_TEARING`, `ALLOW_LOW_LATENCY` (NVIDIA Reflex through
`NRILowLatency`), `LATEST_READY` (`VK_EXT_present_mode_fifo_latest_ready`, `v192`) and
`PRESENT_TIMING`. Frame pacing is first-class: `WaitForPresent(presentId)` and
`GetPresentTimings` use `VK_KHR_present_id2`/`present_wait2` _exclusively_ on Vulkan ([README][readme]).
`AcquireNextTexture` and `QueuePresent` return `OUT_OF_DATE` on Vulkan/WebGPU; resizing is the
application's job.

**Device loss** is a `Result` value: `DEVICE_LOST` _"may be returned by `QueueSubmit*`,
`*WaitIdle`, `AcquireNextTexture`, `QueuePresent`, `WaitForPresent`"_ ([`NRIDescs.h`][descs-h-result]).
`DeviceCreationDesc::deviceLostInfoLevel` (`VERBOSE` enables D3D12 DRED breadcrumbs) and
`nriReportDeviceLostInfo` (`v191`) return a backend dump; `VK_EXT_device_fault` is in the supported
list. Recovery means destroying and recreating the device — NRI offers no rebuild helper (see
[device loss][c-device-loss]).

**Headless** use needs nothing special: the swap chain is an optional interface, `nriEnumerateAdapters`
reports `SOFTWARE`/`VIRTUAL` architectures (`v180`), and the `NONE` backend
([`Source/NONE/ImplNONE.cpp`][none]) creates a device that claims every feature and does nothing —
useful for exercising engine code paths in CI without a GPU.

---

## Portability and hardware floor

The floor is unusually low for a "modern" layer, because D3D11 is a backend: Vulkan 1.2 plus
`VK_KHR_synchronization2` (1.3/1.4 need fewer extensions), D3D11 feature level 11.0, D3D12 at
feature level 11.0 (Windows SDK 10.0.20348, the last pre-Agility SDK), Metal through MoltenVK on
older Apple systems, native Metal 4 on macOS/iOS 26 ([README][readme], [`DeviceD3D11.hpp`][devd3d11]).
Optional capability is reported through a large `DeviceDesc` tree — `tiers` (`bindless`,
`resourceBinding`, `rayTracing`, `shadingRate`, `memory` …), `features` and `shaderFeatures` — and
the header names GPU generations per tier: resource-binding tier 2 is _"NVIDIA GTX 16xx & RTX series,
AMD R9 & RX series, Intel Arc & Skylake+"_ ([`NRIDescs.h`][descs-h-tiers]). `NRIHelper`'s
`nriFitPipelineLayoutSettingsIntoDeviceLimits` shrinks a desired layout to what the device allows.

**Tile-based GPUs** got explicit attention late: `v177` (2025-12-29) _"finally reached friendliness
with Tile-Based Rendering (TBR/TBDR) architectures"_ through load/store ops, MSAA resolve and input
attachments via `VK_KHR_dynamic_rendering_local_read` ([release notes][rel-177]); `v179` added ETC2
and ASTC formats; `v191` added Android builds and swap chains. See
[render passes and tile-based GPUs][c-tbdr].

**Software rasterizers**: nothing in the Vulkan backend excludes lavapipe or SwiftShader (both
expose Vulkan 1.3 with synchronization2), and the adapter enumeration classifies software devices;
this survey did not run NRI on them, so treat lavapipe support as plausible, not verified.

---

## Tooling and validation

NRI has **its own validation layer**, implemented as a wrapping backend (`Source/Validation/`, about
9.3k lines) enabled with `DeviceCreationDesc::enableNRIValidation`. It checks argument and usage
validity — roughly 970 `NRI_RETURN_ON_FAILURE` checks across the directory (`grep -rn` count),
e.g. that barrier access bits are supported by the resource's usage and that texture-barrier
mip/layer ranges are in bounds ([`CommandBufferVal.hpp`][cbval]). It does **not** track resource
states, so a wrong-but-valid barrier passes; that remains the job of the native layers, which
`enableGraphicsAPIValidation` (plus D3D12 GPU-based validation, `v192`) turns on. Errors flow through
`CallbackInterface::MessageCallback`; `AbortExecution` fires on hard failures.

Profiling hooks are built in: `CmdBeginAnnotation`/`QueueBeginAnnotation` lower to debug labels or
PIX events (if `WinPixEventRuntime.dll` is present), host annotations to NVTX, and
`SetDebugName` names any object. Because NRI adds no hidden work, RenderDoc and PIX captures show the
application's own barriers and descriptor writes one-to-one; `GetCalibratedTimestamps` (`v180`)
aligns CPU and GPU timelines.

---

## Overhead

Per draw, NRI costs one indirect call into a backend method that forwards to the native call with
little translation; there is no hashing, no state cache, no per-resource tracking and no reference
counting in the core. The heavier paths are opt-in: `NRIStreamer` (thread-safe by default, with a
CMake switch `NRI_STREAMER_THREAD_SAFE` because _"`OFF` is faster"_, [README][readme]), D3D11 push-buffer
emulation, and the Validation wrapper.

The only published comparison is the README's _"3–8× slower on the CPU"_ for NVRHI at commit
`2e21b39`. It names neither workloads nor hardware, and NVRHI's
[opt-out ladder](./nvrhi.md#overhead) (permanent states, disabled automatic barriers,
`trackLiveness = false`) can remove much of the tracking it attributes the gap to; this survey
records the claim and found no independent measurement.

---

## API surface and ergonomics

- **Size**: 3,099 lines of core headers (`NRI.h` 294 + `NRIDescs.h` 2,444 + `NRIMacro.h` 361) and
  2,874 lines of extensions (`wc -l Include/*.h Include/Extensions/*.h`). `CoreInterface` alone is
  118 function pointers. Compare [No Graphics API][nga]'s "one screen" prototype — NRI is roughly
  20× larger because it exposes everything D3D12 and Vulkan both have.
- **C ABI**: every type is a plain struct, enum or opaque pointer; `NRIMacro.h` maps `NriStruct(X)`
  to `nri::X` in C++ or `NriX` in C. The [README][readme] lists community bindings in C#
  (`SharpNRI`) and Odin (`NRI-Odin`).
- **Handles** are opaque pointers with explicit `Destroy*` — no reference counting and no deferred
  destruction; the application must not destroy anything the GPU may still use.
- **Ergonomics**: descriptor structs are verbose (a barrier is three nested structs), but defaults
  are zero-initialized and C++ has designated-initializer-friendly layouts. The breaking-change lists
  in every release ([v191][rel-191] renames ray-tracing, fence and buffer-usage members) show the
  surface is still moving.
- **From D**: the C header imports directly through ImportC. Checked for this survey: a `.c` file
  defining `NRI_FORCE_C` and including `NRI.h` with the DeviceCreation, Helper, Streamer, SwapChain
  and DescriptorHeap extensions type-checks under both DMD 2.115 and LDC 1.43
  (`dmd -c -o- -P-I$NRI/Include app.d nri_c.c`), with `NriCoreInterface.sizeof == 944` (118 pointers) — the
  function-table design is the friendliest binding shape in this survey for a D consumer (linking
  and running were not attempted).

---

## Strengths

- **Truly explicit and honest about it**: every NRI entity has a native counterpart, barriers and
  layouts pass through, and nothing is allocated or synchronized behind the application's back in
  the core.
- **Covers both barrier philosophies**: global, buffer and texture barriers in one call; the Metal 4
  backend proves the same API can lower to stage-only barriers.
- **Bindless ladder up to true descriptor heaps**, on D3D12 SM 6.6 and the new `VK_EXT_descriptor_heap`,
  without dropping descriptor sets for older hardware.
- **Breadth**: D3D11 through Metal 4 and WebGPU, ray tracing with opacity micromaps and SER, mesh
  shaders, video encode/decode, upscalers (DLSS, FSR, XeSS, NIS, MetalFX), Reflex and present
  timing.
- **C ABI with versioned function tables** — cheap to bind from any language, ABI-checked at
  `nriGetInterface`.
- **Helpful layering**: Streamer, Helper and Imgui give the conveniences of a tracked RHI as
  optional modules over the explicit core.
- **Documentation lives in the header**: thread safety, per-backend caveats and GPU tiers are inline
  next to each declaration.

## Weaknesses

- **Everything explicit means everything is the application's**: barriers, layouts, lifetimes,
  descriptor-pool sizing and PSO permutations, with only argument-level validation — no state
  tracking to catch a wrong barrier.
- **Legacy shapes retained**: vertex buffers and input layouts, full PSOs, persistent command
  allocators and pre-created descriptor objects; GPU pointers are an afterthought (`v178`).
- **Lowest-common-denominator leaks**: `NONE` access maps to `COMMON` without enhanced barriers
  (_"leading to potential discrepancies with VK"_, [`NRIDescs.h`][descs-h-barriers]); D3D11 drops
  everything but UAV barriers; WebGPU ignores barriers and cannot do true update-after-set.
- **Fast-moving API**: almost every release carries a breaking-change list; `v191` alone renamed
  dozens of members.
- **Uneven backends**: WebGPU is experimental and off by default, Metal 4 needs the 2025 OS
  generation, and the `TODO`s in the WebGPU backend show incomplete query wiring.
- **CPU-cost claim against NVRHI is unpublished methodology.**

---

## Key design decisions and trade-offs

| Decision                                                                  | Rationale                                                                                 | Trade-off                                                                                                |
| ------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------- |
| "A Graphics API, not RHI": no entities beyond the native ones             | Predictable cost; 1:1 mental model with D3D12/Vulkan; middleware-friendly                 | Users still write D3D12-level code; portability to future paradigms (pointers, heaps) arrives as add-ons |
| Enhanced-barrier vocabulary with global + buffer + texture lists          | One description lowers to D3D12 enhanced, legacy, Vulkan sync2 and Metal 4 stage barriers | Per-resource data is redundant on Metal 4/WebGPU and verbose everywhere; layouts stay mandatory          |
| No automatic barriers or lifetime tracking                                | "Better handled in a higher-level abstraction"; zero hidden CPU cost                      | Correctness burden on the app; only native validation layers catch hazards                               |
| Root-signature-shaped `PipelineLayout` + descriptor pools/sets            | Maps to both D3D12 root signatures and Vulkan layouts without a translation layer         | Pool sizing and set management that NGA removes; bindless needs extra flags or the heap extension        |
| `NRIDescriptorHeap` as an extension, CPU-written via `Descriptor` handles | Exposes SM 6.6 / `VK_EXT_descriptor_heap` true bindless while D3D12 stays expressible     | Not NGA's "heap is just memory": no GPU-side writes, view objects remain                                 |
| Both VK-style and D3D12-style memory APIs, VMA/D3D12MA optional           | Engines with their own allocators keep control; others get AMD's allocators for free      | Two ways to do one thing; four abstract memory locations instead of raw memory types                     |
| C-compatible function tables fetched by name and size                     | Stable ABI, cheap validation interposition, easy foreign-language bindings                | One indirect call per command; C++ ergonomics limited to what macros generate                            |
| D3D11 and WebGPU backends kept "where practical"                          | Reach old Windows PCs and the browser from the same code                                  | Their semantics (no barriers, immutable bind groups) leak into feature flags and caveats                 |

---

## Relevance to sparkles

- **Borrow the layering.** A small explicit core (`sparkles:vulkan` today) with optional modules —
  a streamer for per-frame uploads, a helper for initial uploads and memory packing — is how NRI
  gets ergonomics without hiding cost; `sparkles:ui-vulkan`'s canvas renderer already plays the role
  of such a module.
- **Borrow the barrier record shape**, but bias it the way the Metal 4 backend does: one
  `BarrierDesc` with a global list first, resource lists only for layout transitions and
  ownership. On sparkles' targets (desktop Vulkan with `VK_KHR_unified_image_layouts` emerging,
  MoltenVK, lavapipe), global barriers plus image transitions match both NRI and [NGA][nga].
- **Borrow the C-ABI function-table pattern** for any boundary a D RHI exposes to C or other
  languages; ImportC already consumes NRI's headers, so NRI itself is a viable reference backend or
  oracle for a D RHI on Windows/D3D12 that sparkles does not otherwise target.
- **Avoid** the D3D11/WebGPU lowest-common-denominator caveats, the vertex-input and
  persistent-allocator legacy, and NRI's churn-heavy enum renaming: sparkles' D shaders already
  produce SPIR-V, so the HLSL register-space machinery (`VKBindingOffsets`, `NRI.hlsl`) has no use.
- **Watch** `NRIDescriptorHeap` + `VK_EXT_descriptor_heap`: it is the first shipping cross-API
  surface for layout-free bindless on Vulkan and the natural path toward NGA's texture heap.

See also [the sparkles baseline](./sparkles-baseline.md) and the [comparison](./comparison.md).

---

## Sources

- [NVIDIA-RTX/NRI — repository at the surveyed revision][repo] · [README][readme] · [releases (changelog)][releases]
- [`Include/NRI.h` — goals, non-goals, thread safety, `CoreInterface`][nri-h]
- [`Include/NRIDescs.h` — barriers, layouts, pipeline layout, descriptor pool, device description][descs-h]
- [`Include/NRIMacro.h` — C/C++ dual-mode macros][macro-h]
- [`Include/NRI.hlsl` — shader-side binding macros][nri-hlsl]
- [`Include/Extensions/NRIDescriptorHeap.h`][heap-h] · [`NRIStreamer.h`][streamer-h] · [`NRIHelper.h`][helper-h] · [`NRIDeviceCreation.h`][devcreate-h] · [`NRISwapChain.h`][swapchain-h] · [`NRIWrapperVK.h`][wrapper-vk-h]
- [`Source/Creation/Creation.cpp` — `nriGetInterface`][creation-cpp]
- Backend barrier lowering: [Vulkan][cbvk] · [D3D12][cbd3d12] · [Metal 4][cbmetal] · [D3D11][cbd3d11] · [WebGPU][cbwgpu]
- [`Source/D3D11/CommandBufferEmuD3D11.h` — D3D11 command-buffer emulation][cbemu]
- [`Source/VK/DeviceVK.hpp` — `VK_EXT_descriptor_heap` and unified-layout queries][devicevk]
- [`Source/Validation/CommandBufferVal.hpp` — NRI validation][cbval] · [`Source/NONE/ImplNONE.cpp` — dummy backend][none]
- [NRISamples `Triangle.cpp`][triangle]
- Release notes: [v177][rel-177] · [v178][rel-178] · [v191][rel-191]
- [D3D12 Enhanced Barriers specification][d3d12-eb] · [HLSL SM 6.6 dynamic resources][sm66] · [`VK_EXT_descriptor_heap` proposal][vk-desc-heap]
- [Vulkan Memory Allocator][vma] · [D3D12 Memory Allocator][d3d12ma] · [ShaderMake][shadermake]
- [Sebastian Aaltonen, "No Graphics API" (2025-12-16)][nga]
- Related: [NVRHI](./nvrhi.md) · [NVRHI as a Vulkan wrapper](../vulkan/cpp-nvrhi.md) · [No Graphics API implementation](./no-graphics-api/implementation.md) · [Concepts][c-rhi] · [Index](./index.md)

<!-- References -->

[repo]: https://github.com/NVIDIA-RTX/NRI/tree/b42df21708d398399bf080ba990813fd95a6128a
[readme]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/README.md
[releases]: https://github.com/NVIDIA-RTX/NRI/releases
[rel-177]: https://github.com/NVIDIA-RTX/NRI/releases/tag/v177
[rel-178]: https://github.com/NVIDIA-RTX/NRI/releases/tag/v178
[rel-191]: https://github.com/NVIDIA-RTX/NRI/releases/tag/v191
[include-dir]: https://github.com/NVIDIA-RTX/NRI/tree/b42df21708d398399bf080ba990813fd95a6128a/Include
[source-dir]: https://github.com/NVIDIA-RTX/NRI/tree/b42df21708d398399bf080ba990813fd95a6128a/Source
[nri-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRI.h
[nri-h-goals]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRI.h#L13-L36
[nri-h-memory]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRI.h#L111-L134
[nri-h-descsets]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRI.h#L136-L150
[nri-h-host]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRI.h#L253-L259
[descs-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h
[descs-h-heaps]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L91-L94
[descs-h-result]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L111-L117
[descs-h-barriers]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L429-L446
[descs-h-barrierdesc]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L650-L703
[descs-h-sharing]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L613-L727
[descs-h-memloc]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L811-L816
[descs-h-layout]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L1043-L1270
[descs-h-pipelines]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L1616-L1677
[descs-h-submit]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L1904-L1921
[descs-h-tiers]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L2270-L2291
[descs-h-bytecode]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIDescs.h#L2319-L2323
[macro-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRIMacro.h
[nri-hlsl]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/NRI.hlsl
[heap-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/Extensions/NRIDescriptorHeap.h
[streamer-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/Extensions/NRIStreamer.h
[helper-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/Extensions/NRIHelper.h
[devcreate-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/Extensions/NRIDeviceCreation.h
[swapchain-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/Extensions/NRISwapChain.h
[wrapper-vk-h]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Include/Extensions/NRIWrapperVK.h
[creation-cpp]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/Creation/Creation.cpp#L739-L760
[cbvk]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/VK/CommandBufferVK.hpp
[cbd3d12]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/D3D12/CommandBufferD3D12.hpp
[cbmetal]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/Metal/CommandBufferMetal.hpp#L462-L520
[cbd3d11]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/D3D11/CommandBufferD3D11.hpp#L732-L800
[cbwgpu]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/WGPU/CommandBufferWGPU.hpp#L1908-L1911
[cbemu]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/D3D11/CommandBufferEmuD3D11.h
[devd3d11]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/D3D11/DeviceD3D11.hpp#L201
[devicevk]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/VK/DeviceVK.hpp
[devicevk-heap]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/VK/DeviceVK.hpp#L1425-L1435
[cbval]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/Validation/CommandBufferVal.hpp#L175-L280
[none]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/Source/NONE/ImplNONE.cpp
[samples-repo]: https://github.com/NVIDIA-RTX/NRISamples/tree/c9f1acca38570b1a00ae54f06b4074565eb447ac
[triangle]: https://github.com/NVIDIA-RTX/NRISamples/blob/c9f1acca38570b1a00ae54f06b4074565eb447ac/Source/Triangle.cpp#L528-L700
[d3d12-eb]: https://microsoft.github.io/DirectX-Specs/d3d/D3D12EnhancedBarriers.html
[sm66]: https://microsoft.github.io/DirectX-Specs/d3d/HLSL_SM_6_6_DynamicResources.html
[vk-desc-heap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_EXT_descriptor_heap.adoc
[vma]: https://github.com/GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator/tree/0f1a757da579831283413295cc7f3b47eb521c77
[d3d12ma]: https://github.com/GPUOpen-LibrariesAndSDKs/D3D12MemoryAllocator/tree/effc7adce42a12b4fec956826baaff19d7e26b19
[shadermake]: https://github.com/NVIDIA-RTX/ShaderMake/tree/d7550f0fc69e724461eafbb0462467f2bec1b708
[nga]: ./no-graphics-api/index.md
[sl-dxc]: ../shading-languages/dxc.md
[c-rhi]: ./concepts.md#render-hardware-interface-rhi
[c-tiers]: ./concepts.md#abstraction-tiers
[c-gpu-ptr]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-root]: ./concepts.md#root-arguments
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-dynamic]: ./concepts.md#dynamic-state
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ./concepts.md#image-layouts
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-tbdr]: ./concepts.md#render-passes-and-tile-based-gpus
[c-xcomp]: ./concepts.md#shader-cross-compilation
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-device-loss]: ./concepts.md#device-loss
