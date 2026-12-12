# Wicked Engine `wiGraphics` (C++)

The graphics layer of a one-maintainer open-source engine: a virtual `GraphicsDevice`
interface over D3D12, Vulkan 1.3 and Metal 4 that went bindless-by-default early, keeps a
slot-binding fallback beside it, and exposes explicit resource-list barriers — the closest
_shipping engine RHI_ in this survey to [No Graphics API][nga]'s data model, and a
useful measure of how far it still is from NGA's pointers and global barriers.

| Field                 | Value                                                                                                                                                                                                                                                                                          |
| --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Language**          | C++17 (engine); HLSL shaders compiled with DXC                                                                                                                                                                                                                                                 |
| **License**           | MIT ([`LICENSE.txt`][license])                                                                                                                                                                                                                                                                 |
| **Repository**        | [turanszkij/WickedEngine][repo] — RHI in [`wiGraphics.h`][wigraphics] + [`wiGraphicsDevice.h`][widevice], one `.h`/`.cpp` pair per backend                                                                                                                                                     |
| **Documentation**     | [C++ Documentation § Graphics][docs-graphics]; devblog posts [_Bindless Descriptors_][blog-bindless] (2021-04-06), [_Graphics API abstraction_][blog-abstraction] (2021-05-06), [_Wicked Engine's graphics in 2024_][blog-2024] (2024-12-10)                                                   |
| **Key authors**       | János Turánszki (`turanszkij`), essentially sole author of the graphics layer                                                                                                                                                                                                                  |
| **Category**          | [engine RHI][tiers]                                                                                                                                                                                                                                                                            |
| **Backends**          | D3D12 ([`wiGraphicsDevice_DX12.cpp`][dx12-cpp], default on Windows), Vulkan ([`wiGraphicsDevice_Vulkan.cpp`][vk-cpp], default on Linux), Metal 4 ([`wiGraphicsDevice_Metal.cpp`][mtl-cpp], default on macOS/iOS); Xbox Series and PS5 backends exist outside the public tree; DX11 was removed |
| **Hardware floor**    | Vulkan 1.3 with descriptor indexing + update-after-bind and `dynamicRendering`; D3D12 with Shader Model 6.0; a device in `MTL::GPUFamilyMetal4`                                                                                                                                                |
| **Revision surveyed** | `42f03d3b89adf2afe6087555b8d96e6399a24dd2` (2026-12-10)                                                                                                                                                                                                                                        |

> [!NOTE]
> The three wickedengine.net posts cited here returned HTTP 404 at their original URLs on
> 2026-12-11; they are cited through Wayback Machine snapshots, and every blog quote below
> was checked against those snapshots. The blog posts are from 2021 and 2024. Where the
> code at the surveyed revision differs from them, the code wins, and the text says so.

---

## Overview

### What it solves

Wicked Engine is a full 3D engine (editor, Lua scripting, path tracer, DDGI, mesh-shader-ready
visibility buffer), and `wiGraphics` is the seam that lets that renderer be written once. Its
author states the goal as an interface through which engine code can "define rendering
intentions without knowing which API is executed with"
([_Graphics API abstraction_][blog-abstraction]). Unlike [NVRHI][nvrhi] or [NRI][nri], it is
not a stand-alone library. It is shaped entirely by one renderer's needs, and it shows
which NGA-style ideas a production renderer adopts once nobody else's API has to be kept
working. It also shows which ideas it does not adopt.

### Design philosophy

Four positions recur in the source and the posts:

1. **Bindless is the default.** The slot model is kept for per-frame constants and
   utilities. Everything else is indexed from a global heap. The binding limits in
   [`wiGraphicsDevice.h`][widevice-limits] say so in a comment:

   > `// It's OK increase these limits if not enough`
   > `// But it's better to refactor shaders to use bindless descriptors if they require more resources`

   By 2024 the author reports: "Bindless resources are now used everywhere. Even for simple
   forward rendering, there is no resource binding at all." ([2024 post][blog-2024])

2. **Keep the device small.** "In general I am a fan of not exposing anything from the
   GraphicsDevice that can be implemented on a higher level" ([abstraction post][blog-abstraction]).
   For example, there is no `GenerateMips`, and texture-region copies are done with shaders.

3. **Simplified submission.** `SubmitCommandLists()` submits every command list begun since
   the last submit, in begin order. The post calls this "a highly simplified interface compared
   to what the native graphics APIs provide" ([abstraction post][blog-abstraction]).

4. **Barriers stay the user's job.** There is no automatic tracking, and correctness on
   the explicit APIs is the strict superset. When DX11 still existed, "implementing
   something correctly in DX11 will not ensure that DX12 and Vulkan will work correctly"
   ([abstraction post][blog-abstraction]).

The comparison with [NGA][nga] is close on points 1 and 3. NGA also wants a single global
texture heap indexed by 32-bit integers, and transient command buffers. It parts ways on
point 4 and on the data path. NGA's root argument is a raw 64-bit GPU pointer to
user-defined memory. Wicked's is a small push-constant block that holds _descriptor indices_.

---

## How it works

The public RHI is two headers. [`wiGraphics.h`][wigraphics] holds plain descriptor structs,
enums and the handle types (`GPUBuffer`, `Texture`, `Sampler`, `Shader`, `PipelineState`,
`GPUBarrier`, `RenderPassImage`, …). [`wiGraphicsDevice.h`][widevice] holds the abstract
`GraphicsDevice` class: `Create*` functions, `GetDescriptorIndex`, and the command-recording
virtuals, which all take a `CommandList` handle. Each backend is one class in one `.h`/`.cpp`
pair (`GraphicsDevice_Vulkan`, `GraphicsDevice_DX12`, `GraphicsDevice_Metal`). The shader
side is in [`shaders/globals.hlsli`][globals] (the bindless arrays and the default root
signature) and in `ShaderInterop*.h` headers shared between C++ and HLSL
([`ShaderInterop.h`][interop]).

A minimal "dispatch" from the engine's texture painter
([`wiRenderer.cpp` L3546–L3600][renderer-paint], trimmed) shows the whole data path. Explicit
image barriers bracket the work, descriptor indices are queried and written into a
push-constant struct, and one global memory barrier separates dispatches:

```cpp
// WickedEngine/wiRenderer.cpp (ProcessDeferredTextureRequests, trimmed)
PushBarrier(GPUBarrier::Image(&params.editTex, params.editTex.desc.layout, ResourceState::UNORDERED_ACCESS));
FlushBarriers(cmd);

device->BindComputeShader(&shaders[CSTYPE_PAINT_TEXTURE], cmd);
params.push.texture_brush  = device->GetDescriptorIndex(&params.brushTex, SubresourceType::SRV);
params.push.texture_output = device->GetDescriptorIndex(&params.editTex, SubresourceType::UAV);
device->PushConstants(&params.push, sizeof(params.push), cmd);
device->Dispatch(dispatch_dim, dispatch_dim, 1, cmd);
device->Barrier(GPUBarrier::Memory(&params.editTex), cmd);

PushBarrier(GPUBarrier::Image(&params.editTex, ResourceState::UNORDERED_ACCESS, params.editTex.desc.layout));
FlushBarriers(cmd);
```

The shader ([`paint_textureCS.hlsl`][paint-cs]) declares the same struct through a
`PUSHCONSTANT` macro. It indexes the typed bindless arrays, and `descriptor_index()` clamps
a `-1` ("no resource") to the null descriptor that is always kept in slot 0:

```hlsl
// WickedEngine/shaders/paint_textureCS.hlsl
PUSHCONSTANT(push, PaintTexturePushConstants);
...
RWTexture2D<float4> texture_output = bindless_rwtextures[descriptor_index(push.texture_output)];
[branch]
if(push.texture_brush >= 0)
{
    Texture2D texture_brush = bindless_textures[descriptor_index(push.texture_brush)];
    ...
}
```

`PUSHCONSTANT` expands to `[[vk::push_constant]]` under SPIR-V and to a `ConstantBuffer` at
register `b999` elsewhere ([`ShaderInterop.h` L45–L52][interop-push]). The `PaintTexturePushConstants`
struct sits in [`ShaderInterop_Renderer.h`][interop-renderer], which both C++ and HLSL compile.

---

## Resources and memory

- **Typed resources, not memory.** A buffer or texture is created from a descriptor
  (`GPUBufferDesc`, `TextureDesc`) with a three-value `Usage`: `DEFAULT` (GPU only), `UPLOAD`
  (CPU write) or `READBACK` (CPU read) ([`wiGraphics.h` L160–L165][usage]). `GPUResource` exposes
  `mapped_data`/`mapped_size` only for `UPLOAD`/`READBACK` resources
  ([L862–L889][gpuresource]). The public API has **no GPU virtual address**. The Vulkan
  backend sets `VK_BUFFER_USAGE_SHADER_DEVICE_ADDRESS_BIT` on every buffer when the feature
  exists ([`wiGraphicsDevice_Vulkan.cpp` L3811–L3814][vk-bda]), but only for ray-tracing
  internals. This is the clearest gap to NGA, whose whole API is
  [`gpuMalloc` returning a pointer][gpu-pointers].
- **Allocation is the backend's job.** Vulkan and D3D12 suballocate through VMA and D3D12MA.
  Applications do not place resources themselves, with one exception: an **aliasing
  allocator** helper ([`wiGraphicsDevice.h` L452–L509][aliasing]). It sizes a set of textures
  with `GetDeviceTextureMemoryRequirements`, lays them out (several can share one offset),
  and commits a `GPUBuffer` with `ALIASING_TEXTURE_RT_DS`/`NON_RT_DS`. Textures are then
  created with `alias`/`alias_offset`. This is NGA's "size/align query, then create at an
  offset" pattern ([`gpuTextureSizeAlign`][nga]), but it goes through a buffer object rather
  than a raw pointer.
- **Upload paths.** `CreateBuffer2(desc, init_callback, …)` hands the caller a write pointer.
  The header documents a CPU write "and additional GPU copy for non-UMA"
  ([L278–L286][create-buffer]): on discrete GPUs, initial data goes through a staging copy on
  the copy queue, made visible to other queues at the next submit. `CopyBufferAsync` and
  `CopyTextureAsync` submit straight to the copy queue and "can straddle frame boundaries"
  ([L198–L204][async-copy]). Per-frame transient data uses `AllocateGPU()`, a linear
  allocator over a persistently mapped `UPLOAD` buffer that doubles when it runs out
  ([L357–L393][allocate-gpu]). See [upload paths][upload].
- **UMA is detected, ReBAR is not exposed.** `CACHE_COHERENT_UMA` is set on Vulkan when
  there is a single device-local heap ([L3050–L3062][vk-uma]), and on D3D12 from the
  architecture query. On D3D12 UMA, `UPLOAD` buffers come from a custom pool that the GPU may
  also write ([`wiGraphicsDevice_DX12.cpp` L3363–L3373][dx12-uma]). No `Usage` names
  "device-local and CPU-visible" (ReBAR, or D3D12 `HEAP_TYPE_GPU_UPLOAD`). NGA's default
  memory type is exactly that.
- **Sparse/tiled resources** are supported (`SparseUpdate`, `SPARSE_*` capabilities).

## Binding model

Wicked runs **two binding models side by side**. See [binding models][binding] and
[bindless][bindless].

1. **Bindless heap (primary).** `GetDescriptorIndex(resource, SubresourceType, subresource)`
   and `GetDescriptorIndex(sampler)` return an `int` heap index, or `-1` if the resource or
   view does not exist ([`wiGraphicsDevice.h` L109–L110][getdescidx]). Each resource gets its
   descriptor at creation, and so does each subresource from `CreateSubresource`. The
   descriptor lives as long as the resource. Capacity is `BINDLESS_RESOURCE_CAPACITY = 500000`
   and `BINDLESS_SAMPLER_CAPACITY = 256` ("chosen to be addressable by 8 bits",
   [L42–L45][limits]). How the heap is realized differs per backend:
   - **D3D12**: Shader Model 6.6 `ResourceDescriptorHeap[]`/`SamplerDescriptorHeap[]` with
     `CBV_SRV_UAV_HEAP_DIRECTLY_INDEXED` in the root signature. Older targets use unbounded
     descriptor tables over overlapping register spaces
     ([`globals.hlsli` L225–L280, L359–L375][globals-rootsig]).
   - **Vulkan**: **six (seven with ray tracing) separate update-after-bind descriptor sets,
     one per descriptor type** — sampler, storage buffer, uniform texel buffer, sampled image,
     storage image, storage texel buffer, acceleration structure
     ([`wiGraphicsDevice_Vulkan.cpp` L3480–L3525][vk-bindless]). The shader declares a typed
     unbounded array for each, all aliased at `vk::binding(0, set)`. The 2021 post called this
     out: Vulkan "needs to create separate descriptor pools for every distinct resource type"
     ([_Bindless Descriptors_][blog-bindless]). The DXC flags for a single resource heap
     (`-fvk-bind-resource-heap`) are present but commented out
     ([`wiShaderCompiler.cpp` L198–L199][shadercompiler-vk]).
   - **Metal 4**: the resource and sampler heaps are plain `MTL::Buffer`s of
     `IRDescriptorTableEntry`, written by the CPU ([`wiGraphicsDevice_Metal.cpp` L1659–L1672][mtl-heap]).
     This is NGA's "descriptor heap is just GPU memory" model, reached through Apple's
     Metal Shader Converter runtime. On iOS the resource capacity is cut to 100,000 by an
     "ios residency set creation limit" (L1659).
2. **Slot binding (fallback).** `BindResource`/`BindUAV`/`BindConstantBuffer`/`BindSampler`
   fill a `DescriptorBindingTable` of 14 CBV, 16 SRV, 16 UAV and 8 sampler slots, with
   `ROOT_CBV_COUNT = 3` CBVs placed as root descriptors ([L23–L53][limits]). At draw or
   dispatch time, Vulkan allocates and writes a descriptor set for the dirty table from a
   per-frame pool ([`DescriptorBinder::flush`, `wiGraphicsDevice_Vulkan.cpp` L1836–L1852][vk-binder]).
   D3D12 copies into a ring of the shader-visible heap. This is the CPU cost the 2021 post
   set out to remove: "the number one highest CPU costing function that still always showed
   up was the CopyDescriptorsSimple (DX12)" ([_Bindless Descriptors_][blog-bindless]).
3. **Push constants carry the indices.** `PushConstants(data, size, cmd, offset)`
   ([L264][cmdlist-api]). Vulkan reserves `PUSH_CONSTANT_COUNT = 22` dwords for every
   pipeline layout ([`wiGraphicsDevice_Vulkan.cpp` L1523][vk-pushrange]). The D3D12 default
   root signature declares `RootConstants(num32BitConstants=12, b999)` ([`globals.hlsli` L229][globals-rootsig]).
   The 2024 post describes the forward pass as "a small uint4 sized push constant struct"
   holding instance-buffer descriptor and offset, geometry index and material index
   ([2024 post][blog-2024]). The shader chases indices from there: instance → geometry →
   vertex-buffer descriptors, and material → texture descriptors. Vertex data comes from
   `SV_VertexID`. Only the index buffer is still bound ("index buffer is still bound normally").
4. **Static samplers.** Ten immutable samplers sit at `s100`–`s109`
   (`STATIC_SAMPLER_SLOT_BEGIN = 100`). On Metal they are emulated because "they are not
   supported by Metal Shader Converter" ([`wiGraphicsDevice_Metal.h` L40–L42][mtl-h]).

**Against NGA.** The runtime data flow is the one NGA proposes: a small root block, then
indices into a global heap, then user structs. The difference is in what reaches the shader.
NGA passes a _pointer_, so the root struct is unbounded user memory and buffers need no
descriptors at all. Wicked passes ≤ 48–88 bytes of indices, and _buffers_ are reached through
`ByteAddressBuffer` descriptors (`bindless_buffers[idx].Load<T>(offset)`), not addresses.
Safety is by convention, as in NGA. A `-1` index has to be branched around. The 2021 post
warns that an uninitialized descriptor "can result in GPU hangs", and that a missing
`NonUniformResourceIndex` is easy to miss "because the HLSL compiler doesn’t complain about it"
([_Bindless Descriptors_][blog-bindless]). The descriptor-0 null-descriptor guard in
[`globals.hlsli` L24–L28][globals-null] was added later as a mitigation.

## Pipelines and shaders

- **PSO contents.** `PipelineStateDesc` holds shader pointers (VS/PS/HS/DS/GS/MS/AS) and
  pointers to separate `BlendState`, `RasterizerState`, `DepthStencilState` and `InputLayout`
  structs, plus topology, patch control points and sample mask ([`wiGraphics.h` L665–L681][psodesc]).
  It holds **no render-target formats**. Compute uses `BindComputeShader` with no PSO object.
- **Just-in-time format patching.** `CreatePipelineState(desc, pso, renderpass_info = nullptr)`
  ([L98–L99][device-create]): without `renderpass_info`, the real API pipeline is compiled
  lazily on first use. The key is `PipelineHash{pso pointer, renderpass_hash}`
  ([`wiGraphics.h` L1330–L1350][psohash]), looked up in a global map, then in a per-command-list
  worker list, and created on a miss ([`pso_validate`, `wiGraphicsDevice_Vulkan.cpp` L2159–L2204][vk-pso]).
  Worker-created pipelines are merged into the global map at submit. The 2024 post explains
  the reversal: lazy patching stalls once "shaders started to get huge". The heavy
  object-shader pipelines are therefore now pre-compiled with explicit formats, "on low
  priority job system threads" ([2024 post][blog-2024]). This is the
  [PSO explosion][pso] handled by engine policy rather than by API design. NGA's answer is a
  smaller PSO plus separate depth-stencil and blend objects.
- **Dynamic state.** Viewports, scissors, stencil ref, blend factor, depth bounds and shading
  rate are commands. Everything else is in the PSO. See [dynamic state][dynstate].
- **Pipeline cache.** The Vulkan `VkPipelineCache` is persisted to disk and validated against
  `pipelineCacheUUID` (L3540–L3593).
- **Shader language and cross-compilation.** One source language, **HLSL**, compiled by
  **DXC** ([`wiShaderCompiler.cpp`][shadercompiler]). For D3D12 it produces DXIL with the root
  signature embedded via `-rootsig-define WICKED_ENGINE_DEFAULT_ROOTSIGNATURE` (L181). For
  Vulkan, `-spirv -fspv-target-env=vulkan1.3 -fvk-use-dx-layout` with per-class binding
  shifts (L186–L210). For Metal, DXIL is converted by Apple's **Metal Shader Converter**
  (`IRCompilerCreate`, `IRObjectCreateFromDXIL`, … loaded dynamically, L610–L634), not
  through SPIRV-Cross. See [shader cross-compilation][xcompile] and [DXC][dxc]. The Metal
  shader path therefore depends on a closed-source Apple tool.
- **Reflection.** The D3D12 backend deserializes the embedded root signature and
  "optimizes" root-parameter binding from it (`RootSignatureOptimizer`, L1508–L1511). The
  Vulkan backend reflects SPIR-V to build pipeline layouts.

## Synchronization

- **Explicit barriers with resource lists.** `Barrier(const GPUBarrier*, count, cmd)`
  ([`wiGraphicsDevice.h` L260][cmdlist-api]) accepts four kinds
  ([`wiGraphics.h` L683–L762][gpubarrier]): `Memory(resource = nullptr)` (UAV/global),
  `Image(texture, before, after, mip, slice, aspect)`, `Buffer(buffer, before, after)` and
  `Aliasing(before, after)`. States are a D3D12-style `ResourceState` bitmask
  ([L458–L487][resourcestate]). Every texture declares a home `layout` in its `TextureDesc`
  (default `SHADER_RESOURCE`, [L572][texdesc-layout]). The convention is to transition
  away from it and back. See [barriers][barriers] and [image layouts][layouts].
- **What the backends emit.** This is where Wicked shows evidence about NGA's claim:
  - **Vulkan**: `Memory` and `Aliasing` become one `VkMemoryBarrier2` with
    `ALL_COMMANDS → ALL_COMMANDS`, `MEMORY_WRITE → MEMORY_READ`. The resource pointer is
    **ignored** ([`wiGraphicsDevice_Vulkan.cpp` L8719–L8750][vk-barrier]). `Image` and `Buffer`
    become precise `VkImageMemoryBarrier2`/`VkBufferMemoryBarrier2`, with stages derived from
    the states. On the copy and video queues the stages are collapsed to `TRANSFER`/`VIDEO_DECODE`.
    Barriers are batched into per-command-list vectors and flushed before the next command.
  - **Metal 4**: `Barrier()` only records the request. At flush, _all_ barriers of every
    kind collapse into `barrierAfterStages(StageAll, StageAll, visibility)` plus one
    stage-scoped `barrierAfterEncoderStages`. `VisibilityOptionResourceAlias` is set only
    if an aliasing barrier was present ([`wiGraphicsDevice_Metal.cpp` L1299–L1323][mtl-barrier]).
    On Apple hardware a production engine therefore already runs NGA's barrier model: stage
    masks plus a hazard-like flag, no per-resource state.
  - **D3D12**: legacy `ResourceBarrier` transitions. The surveyed revision does not use
    enhanced barriers.
- **Render passes do transitions.** `RenderPassImage` carries `layout_before`/`layout`/`layout_after`.
  The docs say to prefer these over `GPUBarrier` and forbid `Barrier()` inside a render pass
  ([docs § GPU Barriers][docs-barriers]).
- **Queues.** `QUEUE_GRAPHICS`, `QUEUE_COMPUTE`, `QUEUE_COPY`, `QUEUE_VIDEO_DECODE`.
  `WaitCommandList(cmd, wait_for)` adds a dependency at command-list granularity
  ([L216–L219][cmdlist-api]). On Vulkan it is a new binary semaphore signalled by one list
  and waited on by the other ([L7456–L7464][vk-waitcmd]). At the end of each frame **every
  queue waits for every other queue** ("it disables overlapping queues into the next frame",
  [`wiGraphicsDevice_DX12.cpp` L5521–L5535][dx12-framesync]; the same code is in the Vulkan
  and Metal backends).
- **CPU sync** is implicit and frame-based. There are `BUFFERCOUNT = 2` frames in flight,
  with one fence per queue per frame (Vulkan `VkFence`, not [timeline semaphores][timeline]),
  and `SubmitCommandLists()` blocks until frame N−2 completes. `WaitForGPU()` drains everything.
  No user-visible fence or semaphore object exists. That is a simpler surface than NGA's
  `gpuCreateSemaphore`/`gpuWaitSemaphore`, and also less expressive.
- **No render graph** in the RHI. The renderer orders passes by hand. See [render graphs][rendergraph].

## Commands and submission

- **Transient, handle-only command lists.** `CommandList` is a struct holding one
  `void* internal_state` ([`wiGraphicsDevice.h` L13–L21][cmdlist]).
  `BeginCommandList(queue)` returns the next free one (a short lock around a counter,
  `wiGraphicsDevice_Vulkan.cpp` L6653–L6661). It is valid until `SubmitCommandLists()`,
  which submits all lists in begin order and presents the swapchains. There are no
  persistent or reusable command buffers. This matches NGA's
  [transient command buffers][transient] exactly. The abstraction post admits that the
  earlier integer-handle design was "a bit too much and makes them a bit rigid to use".
- **Multithreaded recording.** One thread per `CommandList`, any number of lists. The docs
  call each list "a CPU execution timeline" ([docs § GraphicsDevice][docs-graphics]).
  `Create*` functions are thread-safe on the device.
- **Render passes.** `RenderPassBegin(images, count, cmd, flags)` takes a transient array of
  `RenderPassImage`s (load/store ops, resolve, shading-rate source, transitions). Vulkan
  uses dynamic rendering (`vkCmdBeginRendering`, L7571); the old `CreateRenderPass` object is
  `[[deprecated]]` ([L511–L536][deprecated-rp]). `SUSPENDING`/`RESUMING` flags let a render
  pass span command lists. This is close to NGA's `gpuBeginRenderPass(desc)`. See
  [render passes][renderpass].
- **GPU-driven work.** `Draw*Indirect`, `*IndirectCount`, `DispatchIndirect` and
  `DispatchMesh*` all take `(GPUBuffer*, offset)` argument buffers, not pointers. There is
  also predication (`PredicationBegin`), queries and ray tracing (`DispatchRays`). On Vulkan,
  mesh shaders are detected but **deliberately disabled**: "Mesh shader still has issues on
  Vulkan", citing a DXC issue ([L2706][vk-mesh]).
- **Async compute and copy.** Command lists on `QUEUE_COMPUTE`, plus the immediate
  `CopyBufferAsync`/`CopyTextureAsync`.

## Presentation and device lifecycle

- **Swapchain.** `CreateSwapChain(desc, window, swapchain)`, with recreation when the window
  is `nullptr` ([L90–L91][device-create]). There is HDR colour-space negotiation
  (`GetSwapChainColorSpace`, `IsSwapChainSupportsHDR`), and the back buffer is a regular
  `Texture` via `GetBackBuffer`. Vulkan handles `VK_SUBOPTIMAL_KHR`/`VK_ERROR_OUT_OF_DATE_KHR`
  by recreating (L7495).
- **Frame pacing** is the fixed two-frame ring above. There is no present-timing API.
- **Device loss is fatal.** On D3D12, `DXGI_ERROR_DEVICE_REMOVED`/`RESET` at present calls
  `OnDeviceRemoved()` ([`wiGraphicsDevice_DX12.cpp` L5509–L5515][dx12-lost]). That function
  logs DRED breadcrumbs and page-fault allocations, shows a message box and calls
  `wi::platform::Exit()` (L5817–L5820). There is no recovery path. Vulkan's `vulkan_check`
  only asserts ([`wiGraphicsDevice_Vulkan.h` L33][vk-check]). See [device loss][devloss].
- **Headless.** Not a supported mode of the engine. The Vulkan backend tolerates a swapchain
  without a surface (L3693), but the surveyed tree has no offscreen-only path or tests.

## Portability and hardware floor

- **Backends and platforms.** D3D12 (Windows, Xbox), Vulkan (Linux; Windows via `vulkan`
  argument), Metal 4 (macOS, iOS), PS5 (private) ([`README.md`][readme]). **No Android** at
  the surveyed revision: the Vulkan backend has only `VK_USE_PLATFORM_WIN32_KHR`-specific
  code paths, and there is no Android project.
- **Floors** (all enforced at device creation):
  - Vulkan: `apiVersion = VK_API_VERSION_1_3` (L2251). Debug asserts on `dynamicRendering`,
    `geometryShader`, `textureCompressionBC`, `imageCubeArray` and others (L2642–L2650).
    The full descriptor-indexing feature set with update-after-bind for every descriptor type
    (L3482–L3496). Required BC compression and geometry shaders put typical mobile
    tile-based GPUs out of reach.
  - D3D12: tries feature levels 12_2 → 11_0, then **requires Shader Model 6.0** with a
    fatal error otherwise (L2786). Bindless uses SM 6.6 heap indexing when targeted.
  - Metal: `MTL::GPUFamilyMetal4` or exit ([`wiGraphicsDevice_Metal.cpp` L1608–L1612][mtl-floor]).
    The shader converter's minimum family is set to `IRGPUFamilyMetal3`
    ([`wiShaderCompiler.cpp` L719][shadercompiler]). _Unverified:_ which Apple GPUs report
    `GPUFamilyMetal4` (Apple's Metal 4 material lists Apple-silicon M1/A14 and later).
- **Capability querying.** `CheckCapability(GraphicsDeviceCapability)` flags: tessellation,
  conservative raster, ROV, VRS tiers, mesh shader, ray tracing, predication, sparse tiers,
  `CACHE_COHERENT_UMA`, video decode, … ([`wiGraphics.h` L426–L456][caps]). Bindless itself
  is **not** a capability any more (it was in 2021). It is the floor.
- **Software rasterizers.** No stated support. lavapipe exposes Vulkan 1.3 and descriptor
  indexing, but whether the full asserted feature set passes there is _unverified_. WARP
  supports SM 6.x and would likely pass the D3D12 floor (_unverified_).
- **Against NGA's floor.** NGA's min-spec list (Turing, RDNA2, Xe1, M1/A14, Mali-G710,
  Adreno 650) is aimed at mobile too. Wicked's floor is _lower_ on desktop: it runs on Pascal
  and pre-RDNA2 because it needs only descriptor indexing, not pointers. It is _higher_ on
  mobile, where it needs BC and geometry shaders and has no Android at all.

## Tooling and validation

- **Own debug layer: none.** `ValidationMode {Disabled, Enabled, GPU, Verbose}`
  ([`wiGraphics.h` L18–L24][validation]) switches the native layers on: D3D12 debug layer,
  GPU-based validation and Vulkan validation layers, via the `debugdevice`/`gpuvalidation`/`gpu_verbose`
  command-line arguments ([`README.md`][readme]).
- **Debugger friendliness.** `SetName` for resources and shaders. `EventBegin`/`EventEnd`/`SetMarker`
  for captures. DRED breadcrumbs and page-fault reports on D3D12 device removal. The 2021 post
  reports RenderDoc, Nsight and PIX "support bindless pretty well", though bindless capture
  is slower, and GPU-based validation is "very useful as it will report uninitialized
  descriptors". The Metal header disables a texture-view pool because "There are crashes with
  this in graphics debugger" (`USE_TEXTURE_VIEW_POOL`, [L17–L18][mtl-h]).
- **Error reporting.** `Create*` return `bool`. Command recording returns nothing and relies
  on asserts. `GetDescriptorIndex` returns `-1` for "not usable".

## Overhead

- **No published per-draw numbers.** The blog makes qualitative claims only: "Expect big
  savings in CPU performance with bindless", and, honestly, "The GPU time can be worse
  though as the new data structures will probably use more indirections"
  ([_Bindless Descriptors_][blog-bindless]). Startup is reported at under a second with a
  warm driver cache, given background PSO compilation ([2024 post][blog-2024]). None of this
  is measured in the tree.
- **Per-draw CPU path** (from the source): `predraw` runs `pso_validate` (a branch on
  `dirty_pso`, a hash-map lookup on PSO or render-pass change) and `binder.flush`, which
  returns immediately when the slot table is clean. With the bindless-everywhere renderer,
  a typical draw is `PushConstants` + `Draw*`, with no descriptor writes.
- **Ref-counting.** Every handle (`GPUResource`, `Shader`, `Sampler`, `PipelineState`) holds
  a `wi::allocator::shared_ptr<void> internal_state`. Copying a handle touches a refcount.
  Destruction is deferred by the backend until the GPU has passed the frame. Commands take
  `const T*`, so recording does not copy handles.
- **Slot path cost** is a descriptor-set allocation plus `vkUpdateDescriptorSets` per dirty
  flush on Vulkan. That is the path the author measured as the top CPU cost before bindless.

## API surface and ergonomics

- **Size.** `wc -l WickedEngine/wiGraphics.h WickedEngine/wiGraphicsDevice.h` → **2,350 + 549 =
  2,899 lines** for the public RHI. The backends are 9,339 (Vulkan), 7,897 (D3D12) and 5,141
  (Metal) `.cpp` lines. The `wc -l` was run over the `.h`/`.cpp` pairs at the surveyed
  revision. That is roughly 19× NGA's ~150-line prototype header. The extra lines buy ray
  tracing, video decode, sparse resources, VRS, queries and HDR swapchains, none of which
  NGA's header covers.
- **Handle model.** Value-type structs (`Texture`, `GPUBuffer`, …) with a public `desc` and
  a type-erased `shared_ptr` to backend state. `CommandList` is an opaque `void*`. Subresources
  are `int` ids local to their resource. Defaulted member initializers make every
  descriptor usable as `{}`. The abstraction post: "I am personally a fan of providing
  initial default values to everything" ([abstraction post][blog-abstraction]).
- **Language features used across the interface:** C++ virtual dispatch (`GraphicsDevice`
  is an abstract class), `std::function` (`CreateBuffer2` init callback),
  `std::initializer_list`, templates (`BindDynamicConstantBuffer<T>`), `std::string`
  returns, and engine containers (`wi::vector`). The header also deletes `operator new` on
  `GPUResource` ("virtual table is not used").
- **Binding from D.** There is no C ABI. D's `extern(C++)` can bind classes with virtual
  functions, but the `shared_ptr`-bearing handles, `std::function`, `std::string` and
  namespace-scoped templates make a direct binding impractical. A D user would write a C
  shim or, more sensibly, port the design. Each backend being one self-contained `.cpp`
  makes porting a backend file-by-file tractable.

---

## Strengths

- **Bindless is the default in a shipping engine**, not an experiment. The whole renderer
  (forward, visibility buffer, ray tracing, DDGI) runs on index-in-push-constant plus global
  heaps, which shows NGA's data model is practical today on D3D12/Vulkan/Metal 4.
- **The Metal 4 backend already implements NGA-style barriers.** Resource barriers collapse
  into stage-wide barriers with an alias-visibility flag, with no per-resource state.
- **Small, readable device.** One header pair, one file per backend, and helpers (linear
  frame allocator, aliasing allocator, `UpdateBuffer`) built on top of the virtuals rather
  than inside them.
- **Transient command lists and descriptor-free render passes** (dynamic rendering) remove
  two classes of retained objects that NGA also removes.
- **Pragmatic hybrid binding.** The slot model coexists with bindless, which allows
  incremental migration and convenient per-frame constants.
- **Broad feature coverage** (RT pipelines and queries, sparse, VRS, video decode, HDR,
  predication) behind capability flags, and console backends prove the interface ports.

## Weaknesses

- **No GPU pointers in the API.** Buffers are reached through typed descriptors. The root
  block is a few dozen bytes of indices rather than a pointer to arbitrary user memory.
- **Per-resource `ResourceState` barriers with layouts** are still required on Vulkan and
  D3D12. A missing transition is undefined behaviour, and nothing tracks it.
- **Vulkan bindless is fragmented.** There are 6–7 type-segregated descriptor sets, a
  typed HLSL array for every view type, and no use of `VK_EXT_descriptor_buffer`,
  `VK_EXT_mutable_descriptor_type` or descriptor heaps.
- **Coarse queue model.** Every queue joins every other at frame end, waits are at
  command-list granularity, there are no user-visible timeline semaphores, and only two
  frames in flight are allowed.
- **Device loss terminates the process.**
- **Closed tool in the Metal path** (Metal Shader Converter). There is no SPIR-V/MSL route,
  so Apple shaders cannot be built on Linux.
- **No Android or mobile-tiler support.** Required BC compression and geometry shaders
  exclude most mobile GPUs.
- **C++-only API** (virtuals, `shared_ptr`, `std::function`), shaped around one engine.

## Key design decisions and trade-offs

| Decision                                                               | Rationale                                                                                                 | Trade-off                                                                                                       |
| ---------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| Global bindless heaps; `GetDescriptorIndex` returns `int`, `-1` = none | Removes the top CPU cost (`CopyDescriptorsSimple`/`vkUpdateDescriptorSets`); unbounded resources per draw | Undefined behaviour or GPU hang on a bad index; `NonUniformResourceIndex` easy to forget; more GPU indirections |
| Indices in push constants, not GPU pointers                            | Works on D3D12 SM 6.x/Vulkan 1.2-era descriptor indexing/Metal; HLSL lacks first-class pointers           | Root data is capped (22 dwords on Vulkan, 12 root constants on D3D12) and buffers still need descriptors        |
| Keep slot binding beside bindless                                      | Incremental migration; per-frame constants stay convenient                                                | Two binding paths to maintain; slot flushes still cost descriptor writes                                        |
| Explicit `GPUBarrier` with `ResourceState`, no tracking                | Maximum control; no tracking overhead; easy to map to D3D12 legacy barriers                               | Per-resource states/layouts the user must get right; the Metal backend throws them away anyway                  |
| PSO without formats, compiled per render pass on first use             | DX11-like convenience; one PSO usable across targets                                                      | First-use hitches; the engine had to add optional up-front formats and background compilation                   |
| Transient `CommandList`s submitted in begin order                      | Simple multithreaded recording; batched submission                                                        | No reusable command buffers; no fine-grained submit; all lists in a frame submit together                       |
| HLSL + DXC as the single source; Metal via Metal Shader Converter      | One language and compiler for every backend, consoles included                                            | Depends on DXC's SPIR-V backend (mesh shaders disabled on Vulkan) and a closed Apple tool                       |
| Fatal device loss                                                      | Simplicity; DRED diagnostics are logged first                                                             | Not usable where recovery matters (long-running tools, GPU resets)                                              |

## Relevance to sparkles

- **Borrow the runtime data flow.** A tiny push-constant root, then indices into a global
  heap, then user structs fetched by vertex/instance id. This is what `sparkles:ui-vulkan`'s
  2D renderer needs, and Wicked shows that it scales to a full 3D engine. A D RHI can type the
  index (`Handle!Texture`) where Wicked passes raw `int`.
- **Go one step further than Wicked on buffers.** Sparkles' shaders are written in D and
  compiled to SPIR-V, so they are not stuck with HLSL's missing pointers. Buffer device
  addresses can replace the `ByteAddressBuffer` descriptor path (NGA's choice) while
  textures stay heap-indexed.
- **Do not copy the per-type Vulkan descriptor sets.** One heap of mutable descriptors, or
  descriptor buffers or heaps where available, avoids declaring a typed array for every view
  type.
- **Treat Wicked's Metal backend as evidence.** On MoltenVK and AppKit targets, a
  barrier API of stage masks plus an alias flag loses nothing, while resource-list barriers
  are thrown away on that backend.
- **Avoid**: fatal device loss, the frame-end all-queue join, a C++-only surface, and making
  headless (lavapipe) a second-class path. Sparkles CI depends on headless.

---

## Sources

- [turanszkij/WickedEngine — repository][repo] · [`README.md` — platforms, default backends, CLI switches][readme]
- [`WickedEngine/wiGraphics.h` — descriptors, handles, `GPUBarrier`, `ResourceState`, capabilities][wigraphics]
- [`WickedEngine/wiGraphicsDevice.h` — `GraphicsDevice` interface, limits, helpers][widevice]
- [`WickedEngine/wiGraphicsDevice_Vulkan.cpp`][vk-cpp] · [`wiGraphicsDevice_Vulkan.h`][vk-check] · [`wiGraphicsDevice_DX12.cpp`][dx12-cpp] · [`wiGraphicsDevice_Metal.cpp`][mtl-cpp] · [`wiGraphicsDevice_Metal.h`][mtl-h]
- [`WickedEngine/wiShaderCompiler.cpp` — DXC flags, Metal Shader Converter][shadercompiler]
- [`WickedEngine/shaders/globals.hlsli` — bindless arrays, root signature][globals] · [`shaders/ShaderInterop.h` — `PUSHCONSTANT`][interop]
- [`WickedEngine/wiRenderer.cpp` — texture-painting dispatch][renderer-paint] · [`shaders/paint_textureCS.hlsl`][paint-cs] · [`shaders/ShaderInterop_Renderer.h`][interop-renderer]
- [Wicked Engine C++ Documentation — Graphics][docs-graphics]
- [Turánszki, _Bindless Descriptors_ (2021-04-06, Wayback snapshot)][blog-bindless]
- [Turánszki, _Graphics API abstraction_ (2021-05-06, Wayback snapshot)][blog-abstraction]
- [Turánszki, _Wicked Engine's graphics in 2024_ (2024-12-10, Wayback snapshot)][blog-2024]
- [Apple — Metal Shader Converter][msc]
- Related: [No Graphics API][nga] · [NGA implementation][nga-impl] · [NVRHI][nvrhi] · [NRI][nri] · [Daxa][daxa] · [blade][blade] · [Unreal RHI][unreal] · [Godot `RenderingDevice`][godot] · [Comparison][comparison] · [sparkles baseline][baseline] · [DXC][dxc] · [Metal Shading Language][msl]

<!-- References -->

[repo]: https://github.com/turanszkij/WickedEngine/tree/42f03d3b89adf2afe6087555b8d96e6399a24dd2
[license]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/LICENSE.txt
[readme]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/README.md
[docs-graphics]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/Content/Documentation/WickedEngine-Documentation.md#graphics
[docs-barriers]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/Content/Documentation/WickedEngine-Documentation.md#gpu-barriers
[wigraphics]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h
[validation]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L18-L24
[usage]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L160-L165
[caps]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L426-L456
[resourcestate]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L458-L487
[texdesc-layout]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L572
[psodesc]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L665-L681
[gpubarrier]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L683-L762
[gpuresource]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L862-L889
[psohash]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphics.h#L1330-L1350
[widevice]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h
[cmdlist]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L13-L21
[widevice-limits]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L23-L30
[limits]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L23-L57
[device-create]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L90-L102
[getdescidx]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L109-L110
[async-copy]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L198-L204
[cmdlist-api]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L209-L274
[create-buffer]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L278-L306
[allocate-gpu]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L335-L393
[aliasing]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L452-L509
[deprecated-rp]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice.h#L511-L536
[vk-cpp]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp
[vk-pushrange]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L1523
[vk-binder]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L1834-L1852
[vk-pso]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L2159-L2217
[vk-mesh]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L2704-L2708
[vk-uma]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L3050-L3062
[vk-bindless]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L3480-L3525
[vk-bda]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L3811-L3814
[vk-waitcmd]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L7456-L7464
[vk-barrier]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.cpp#L8702-L8870
[vk-check]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Vulkan.h#L33
[dx12-cpp]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_DX12.cpp
[dx12-uma]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_DX12.cpp#L3363-L3373
[dx12-lost]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_DX12.cpp#L5506-L5515
[dx12-framesync]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_DX12.cpp#L5521-L5535
[mtl-cpp]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Metal.cpp
[mtl-barrier]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Metal.cpp#L1299-L1323
[mtl-floor]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Metal.cpp#L1600-L1612
[mtl-heap]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Metal.cpp#L1656-L1697
[mtl-h]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiGraphicsDevice_Metal.h
[shadercompiler]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiShaderCompiler.cpp
[shadercompiler-vk]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiShaderCompiler.cpp#L186-L210
[globals]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/globals.hlsli
[globals-null]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/globals.hlsli#L24-L28
[globals-rootsig]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/globals.hlsli#L225-L375
[interop]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/ShaderInterop.h
[interop-push]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/ShaderInterop.h#L45-L52
[interop-renderer]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/ShaderInterop_Renderer.h#L1775-L1792
[paint-cs]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/shaders/paint_textureCS.hlsl
[renderer-paint]: https://github.com/turanszkij/WickedEngine/blob/42f03d3b89adf2afe6087555b8d96e6399a24dd2/WickedEngine/wiRenderer.cpp#L3546-L3600
[blog-bindless]: https://web.archive.org/web/20260301061654/https://wickedengine.net/2021/04/bindless-descriptors/
[blog-abstraction]: https://web.archive.org/web/20251128022703/https://wickedengine.net/2021/05/graphics-api-abstraction/
[blog-2024]: https://web.archive.org/web/20250818150106/https://wickedengine.net/2024/12/wicked-engines-graphics-in-2024/
[msc]: https://developer.apple.com/metal/shader-converter/
[nga]: ./no-graphics-api/index.md
[nga-impl]: ./no-graphics-api/implementation.md
[nvrhi]: ./nvrhi.md
[nri]: ./nri.md
[daxa]: ./daxa.md
[blade]: ./blade.md
[unreal]: ./unreal-rhi.md
[godot]: ./godot-rendering-device.md
[comparison]: ./comparison.md
[baseline]: ./sparkles-baseline.md
[tiers]: ./concepts.md#abstraction-tiers
[gpu-pointers]: ./concepts.md#gpu-pointers-buffer-device-address
[bindless]: ./concepts.md#bindless-and-descriptor-heaps
[binding]: ./concepts.md#binding-models
[pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[dynstate]: ./concepts.md#dynamic-state
[barriers]: ./concepts.md#barriers-resource-lists-vs-global
[layouts]: ./concepts.md#image-layouts
[rendergraph]: ./concepts.md#render-graphs
[timeline]: ./concepts.md#timeline-semaphores
[transient]: ./concepts.md#transient-command-buffers
[renderpass]: ./concepts.md#render-passes-and-tile-based-gpus
[xcompile]: ./concepts.md#shader-cross-compilation
[upload]: ./concepts.md#upload-paths-rebar-uma-staging
[devloss]: ./concepts.md#device-loss
[dxc]: ../shading-languages/dxc.md
[msl]: ../shading-languages/msl.md
