# NVRHI — NVIDIA Rendering Hardware Interface (C++)

NVIDIA's tracked cross-API RHI — one refcounted C++ interface over D3D12 and Vulkan 1.3 that places barriers, defers destruction, sub-allocates uploads and versions constant buffers for the application, and the production-proven counterpart to NVIDIA's own explicit [NRI](./nri.md).

| Field             | Value                                                                                                                                      |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| Language          | C++17                                                                                                                                      |
| License           | MIT                                                                                                                                        |
| Repository        | [NVIDIA-RTX/NVRHI][repo] (formerly `NVIDIAGameWorks/nvrhi`; open-sourced 2021 with [Donut][donut])                                         |
| Documentation     | [`doc/ProgrammingGuide.md`][pg] · [`doc/Tutorial.md`][tut] · [`doc/memory-queries.md`][memq] · [README][readme]                            |
| Key authors       | NVIDIA DevTech (GitHub contributors API, 2026-12-11: `calhsu-nvidia`, `nv-jdeligiannis`, `nv-aallan`, `chrisd-work` among the most active) |
| Category          | `tracked cross-API RHI` ([tiers][c-tiers])                                                                                                 |
| Backends          | D3D12, Vulkan 1.3; validation wrapper. **D3D11 removed on 2026-11-12** ([`9b1d021`][d3d11-removal]); no Metal, WebGPU or console backends  |
| Hardware floor    | Vulkan 1.3 with dynamic rendering; D3D12 with Windows SDK 10.0.22621; Windows or Linux, x64 or ARM64 only ([README][readme])               |
| Revision surveyed | [`648f745142a929a1a61c91799a3be1f6969bbcf8`][repo] (2026-11-12); no tagged releases — rolling `main`                                       |

> [!NOTE]
> NVRHI's _Vulkan_ synchronization, handle lifetime, type-level techniques and validation wrapper are
> covered in depth in the Vulkan-wrappers deep-dive [`../vulkan/cpp-nvrhi.md`][vk-nvrhi]. This page
> does not repeat them; it studies NVRHI as a **cross-API RHI design**: its binding model, its
> resource and upload model, how the same abstraction lowers to D3D12, and how it contrasts with
> [NRI](./nri.md) and [No Graphics API][nga]. That deep-dive was written while NVRHI still shipped a
> D3D11 backend; at the surveyed revision it does not.

---

## Overview

### What it solves

NVRHI exists so that NVIDIA's SDK samples — RTXDI, RTXGI, RTX Path Tracing, Mega Geometry, Neural
Shading, the [Donut][donut] framework — can be written once and run on D3D12 and Vulkan without each
sample re-implementing barrier placement, descriptor management, upload rings and deferred
destruction ([README][readme]). Its premise is that most rendering code does not want to think about
any of those, and that the ones that do can opt out locally. The [programming guide][pg] states the
contract:

> _"The library tracks the resources created by the application, where they are used, when the GPU
> work using the resources finishes, and when it's safe to release the resources. The library also
> implements resource state tracking and automatic barrier placement … Finally, the library
> implements automatic handling of GPU data uploads and ray tracing acceleration structure build
> scratch buffers."_ ([`doc/ProgrammingGuide.md`][pg])

### Design philosophy

The guide frames the API as state-object-centric with fewer, fatter calls:

> _"The API uses pipeline state objects (PSOs), graphics state structures, and binding layouts and
> sets. Issuing draws or dispatches takes fewer API calls than using either supported GAPI directly,
> with more state specified through structures. This allows the library to implement efficient state
> caching and reduce the number of calls to the underlying GAPIs."_ ([`doc/ProgrammingGuide.md`][pg])

and its binding system as deliberately its own:

> _"The NVRHI resource binding system is unlike any of the GAPIs. It has two symmetrical parts:
> layouts and sets."_ ([`doc/ProgrammingGuide.md` "Binding Layouts and Sets"][pg])

The result is a [D3D11-flavoured][c-tracking] programming model (`writeBuffer`, `setGraphicsState`,
`draw`) implemented on explicit APIs, with escape hatches at each layer. NRI's README names the
contrast from the other side: NVRHI _"offers a higher-level abstraction with optional automatic
barriers and automatic resource lifetime management, reducing application-side bookkeeping"_
([NRI README][nri-readme]).

---

## How it works

The public interface is [`include/nvrhi/nvrhi.h`][nvrhi-h] (4,057 lines) plus small backend
headers — [`d3d12.h`][d3d12-h] (170), [`vulkan.h`][vulkan-h] (92), [`validation.h`][validation-h]
(30), [`utils.h`][utils-h] (148), [`nvrhiHLSL.h`][hlsl-h] (269, HLSL-side structs for ray tracing
clusters and the like) and `common/` (`resource.h`, `containers.h`, …), 5,607 lines in all
(`wc -l include/nvrhi/*.h include/nvrhi/*/*.h`). `IDevice` declares 68 `virtual` methods and
`ICommandList` 62 (counted with `grep -c virtual` over each class body). The application creates the
native device and queues itself and wraps them with `nvrhi::d3d12::createDevice` or
`nvrhi::vulkan::createDevice`; NVRHI never creates a `VkInstance` or a swap chain.

A draw, from the [tutorial][tut-draw] (abridged): no barriers, no descriptor writes, no upload
buffer, no command-allocator management.

```cpp
commandList->open();

nvrhi::utils::ClearColorAttachment(commandList, currentFramebuffer, 0, nvrhi::Color(0.f));

float viewProjectionMatrix[16] = {...};
commandList->writeBuffer(constantBuffer, viewProjectionMatrix, sizeof(viewProjectionMatrix));

auto graphicsState = nvrhi::GraphicsState()
    .setPipeline(graphicsPipeline)
    .setFramebuffer(currentFramebuffer)
    .setViewport(nvrhi::ViewportState().addViewportAndScissorRect(nvrhi::Viewport(windowWidth, windowHeight)))
    .addBindingSet(bindingSet)
    .addVertexBuffer(vertexBuffer);
commandList->setGraphicsState(graphicsState);

auto drawArguments = nvrhi::DrawArguments()
    .setVertexCount(std::size(g_Vertices));
commandList->draw(drawArguments);

commandList->close();
nvrhiDevice->executeCommandList(commandList);
```

`setGraphicsState` is where the work happens: it diffs the new state against the current one
(pipeline, framebuffer, binding sets, viewports), runs state tracking for every resource reachable
from the bindings and framebuffer, commits the accumulated barriers, and only then (re)begins
rendering and binds ([`src/vulkan/vulkan-graphics.cpp`][vk-setgfx]).

---

## Resources and memory

Every object descends from `IResource` (`AddRef`/`Release`) and is held through `RefCountPtr<T>`
handles (`BufferHandle`, `TextureHandle`, …); there are no `destroy*` methods
([`common/resource.h`][resource-h]). Creation is **committed by default**: on Vulkan a non-virtual
buffer or texture gets its own `vkAllocateMemory` and is bound at offset 0
([`src/vulkan/vulkan-allocator.cpp`][vk-alloc]); on D3D12 it is a `CreateCommittedResource`. There is
no VMA/D3D12MA integration and no built-in suballocator. Suballocation and aliasing are explicit
and opt-in: create an `IHeap`, create the resource with `isVirtual = true`, query
`getBufferMemoryRequirements`, then `bindBufferMemory(buffer, heap, offset)` — D3D12's placed-resource
model ([programming guide "Buffers"][pg]).

Resource kinds are encoded as `BufferDesc` booleans (`isVertexBuffer`, `isConstantBuffer`,
`canHaveUAVs`, `isAccelStructStorage`, …) plus `cpuAccess` (`None`/`Read`/`Write`), which picks the
memory type ([`nvrhi.h` `BufferDesc`][bufferdesc]). Textures are GPU-only:

> _"Textures are GPU-only, they cannot be read or written by the CPU; for that purpose, there is a
> special object called "Staging texture"."_ ([`doc/ProgrammingGuide.md` "Textures"][pg])

**GPU addresses** exist (`IBuffer::getGpuVirtualAddress`, used for ray-tracing inputs and
`nvrhiHLSL.h` structures), but shaders receive data through binding sets; there is no pointer-based
root argument ([GPU pointers][c-gpu-ptr]).

**Upload paths** are where NVRHI is most "tracked":

- `ICommandList::writeBuffer`/`writeTexture` copy CPU data through the command list's **upload
  manager**, which sub-allocates chunks (default 64 KiB, `CommandListParameters::uploadChunkSize`)
  from upload-heap buffers and recycles them when the GPU finishes ([`nvrhi.h`
  `CommandListParameters`][cmdlist-params]). The header warns that this memory _"is only freed when
  the command list object is destroyed"_, and recommends a dedicated command list for bulk uploads.
- **Volatile constant buffers** are NVRHI's signature feature: a buffer that exists only between a
  `writeBuffer` and the end of the command list. On D3D12 each write sub-allocates from the upload
  buffer and binds as a root constant-buffer view; on Vulkan the buffer is statically
  `maxVersions` times larger and bound with dynamic offsets, so an undersized `maxVersions` is a
  runtime error ([programming guide "Buffers"][pg], [`src/d3d12/d3d12-graphics.cpp`][d3d12-vcb]).
- **Staging textures** (mappable buffers underneath) for explicit upload and readback; mapped
  `cpuAccess` buffers for ReBAR-style direct writes. There is no notion of a device-local
  host-visible ([ReBAR][c-upload]) memory class distinct from `cpuAccess = Write`.

---

## Binding model

NVRHI's [binding model][c-binding] is **immutable layouts plus immutable, pre-filled sets**:

- A `BindingLayout` lists `BindingLayoutItem`s — a `ResourceType` (`Texture_SRV`,
  `TypedBuffer_UAV`, `StructuredBuffer_SRV`, `RawBuffer_UAV`, `ConstantBuffer`,
  `VolatileConstantBuffer`, `Sampler`, `RayTracingAccelStruct`, `PushConstants`, …) and an
  HLSL-style slot — with one visibility mask and register space per layout
  ([`nvrhi.h` `ResourceType`][resourcetype]). A pipeline takes up to `c_MaxBindingLayouts = 8`.
- A `BindingSet` mirrors its layout item for item with actual resources and optional subresource
  ranges and formats; NVRHI creates the views internally (_"The application does not need to create
  any view objects for such subresource bindings"_, [programming guide][pg]).
- Binding at draw time is a pointer in `GraphicsState::bindings`. The guide's claim — _"Binding the
  resources to the GAPI is very cheap with this model, because all descriptors are pre-filled at the
  time each binding set is created"_ — moves the cost to set creation: on Vulkan every
  `createBindingSet` creates its **own `VkDescriptorPool`** and allocates one set from it
  ([`src/vulkan/vulkan-resource-bindings.cpp`][vk-bindset]); on D3D12 it allocates a contiguous
  range in NVRHI's shader-visible `StaticDescriptorHeap` and binds with `Set*RootDescriptorTable`.
  Frameworks therefore cache sets: [Donut's `BindingCache`][donut-bindingcache] hashes the whole
  `BindingSetDesc` with `nvrhi::hash_combine` to reuse them.
- [**Root arguments**][c-root]: `PushConstants` (at most `c_MaxPushConstantSize = 128` bytes, one
  block per pipeline, set with `setPushConstants` after the state) and volatile constant buffers
  (at most 6 per layout), which lower to root CBVs on D3D12 ([`nvrhi.h`][nvrhi-limits]).
- Sets **hold strong references** to their resources; the command list holds the set until the GPU
  finishes. `BindingSetDesc::trackLiveness = false` drops that reference for long-lived sets
  ([programming guide][pg]).

[**Bindless**][c-bindless] is a parallel path: `createBindlessLayout` +
`IDescriptorTable` (`createDescriptorTable`, `writeDescriptorTable`, `resizeDescriptorTable`). A
`BindlessLayoutDesc::LayoutType` of `MutableSrvUavCbv`/`MutableSampler` enables SM 6.6
`ResourceDescriptorHeap`/`SamplerDescriptorHeap` (`D3D12_ROOT_SIGNATURE_FLAG_*_HEAP_DIRECTLY_INDEXED`
on D3D12, DXC's `-fvk-bind-resource-heap` + `VK_EXT_mutable_descriptor_type` on Vulkan;
[`nvrhi.h` `BindlessLayoutDesc`][bindless-desc]). NVRHI does **not** use `VK_EXT_descriptor_buffer`
or `VK_EXT_descriptor_heap` (no reference in `src/` at the surveyed revision). The tracked model
stops at the bindless boundary by design:

> _"descriptor tables do not keep strong references to their resources, and therefore provide no
> resource lifetime tracking or automatic barrier placement."_ ([programming guide "Bindless
> Resources"][pg])

That sentence is the most important finding about tracked RHIs in this survey: automatic tracking and
bindless are in tension, and NVRHI resolves it by switching tracking off for exactly the resources
[No Graphics API][nga] makes universal.

---

## Pipelines and shaders

Four immutable pipeline kinds — compute, meshlet (amplification/mesh/pixel), graphics (vertex, hull,
domain, geometry, pixel + input layout + rasterizer/depth-stencil/blend state) and ray tracing
(shader groups, global and local binding layouts) — each with its own state struct and
`set*State` call ([programming guide "Pipelines and States"][pg]). Graphics and meshlet pipelines are
created against a `FramebufferInfo` (attachment formats and sample count) rather than a framebuffer
object; on Vulkan the framebuffer lowers to dynamic rendering (`beginRendering`,
[`vulkan-graphics.cpp`][vk-beginrendering]). [Dynamic state][c-dynamic] is viewports, scissors,
blend constant, stencil reference and shading rate, carried in the state struct. There is no
pipeline cache API (Vulkan pipeline caches and D3D12 PSO libraries are the application's, through
native handles), so the [PSO permutation problem][c-pso] is the application's too.

Shaders are blobs: `createShader(ShaderDesc, binary, size)` takes DXIL or SPIR-V; Vulkan
specialization constants are exposed (`createShaderSpecialization`), and `createShaderLibrary` serves
DXR libraries. There is no reflection: binding layouts are written by hand, and the validation layer
checks set-vs-layout consistency, not set-vs-shader. Permutations are handled **outside** NVRHI by
NVIDIA's [ShaderMake][shadermake], which batch-compiles HLSL or Slang to DXBC/DXIL/SPIR-V/Metal
_"a native binary, a header file, and a binary or header blob (containing all permutations for a
given input shader file)"_; Donut's `ShaderFactory` picks a permutation from the blob with
`ShaderMake::FindPermutationInBlob` ([`ShaderFactory.cpp`][donut-shaderfactory]). Like NRI, NVRHI's
`VulkanBindingOffsets` applies per-register-class shifts so one HLSL source works on both APIs (see
[shader cross-compilation][c-xcomp], [`../shading-languages/dxc.md`][sl-dxc]).

---

## Synchronization

[Automatic state tracking][c-tracking] with per-command-list trackers, D3D12 `ResourceStates`
vocabulary, three cross-command-list policies (`beginTracking*State`/`set*State` bracketing,
`keepInitialState`, `setPermanent*State`), automatic UAV barriers and a global opt-out
(`setEnableAutomaticBarriers(false)`) — all detailed, with source, in
[`../vulkan/cpp-nvrhi.md` § Synchronization safety][vk-nvrhi-sync]. What is new for a cross-API
reading:

- **The same tracker lowers to three barrier dialects.** Vulkan gets one batched
  `vkCmdPipelineBarrier2` per flush; D3D12 gets `ID3D12GraphicsCommandList7::Barrier` with
  `D3D12_BARRIER_GROUP`s when `enableEnhancedBarriers` (default `true`) and the device supports
  them, or legacy `ResourceBarrier` otherwise ([`src/d3d12/d3d12-state-tracking.cpp`][d3d12-st],
  [`d3d12.h` `DeviceDesc`][d3d12-desc]). Enhanced-barrier support landed on 2026-06-16
  ([`8e8c36e`][eb-commit], merged as `!89`); a September fix for _"incompatible sync and access bits for combined
  resource states"_ ([`3da8ca0`][eb-fix]) shows how lossy the state-bitmask → sync/access lowering is.
- **Per-resource, always.** The model is inherently a [resource-list][c-barriers] model: states are
  tracked per resource and subresource, buffer barriers cover the whole buffer, and nothing in the
  public API expresses a global (memory-only) barrier except UAV barriers. This is the opposite of
  NGA's stage-mask barriers and of NRI's `GlobalBarrierDesc`.
- **Queues and fences**: up to three queues (graphics required, compute and copy optional) supplied
  at device creation; `executeCommandLists` returns a 64-bit instance on the queue's internal
  timeline; `queueWaitForCommandList(waitQueue, executionQueue, instance)` orders queues;
  `IEventQuery` and `waitForIdle` sync the host. The Vulkan device exposes
  `queueWaitForSemaphore`/`queueSignalSemaphore` for external timeline semaphores
  ([`vulkan.h`][vulkan-h]). No [render graph][c-rendergraph]; Donut's render passes are plain code.

---

## Commands and submission

An NVRHI command list is a **fat, reusable object**: it owns a round-robin set of native command
buffers/allocators, an upload manager, an acceleration-structure scratch manager and a state tracker,
and may be re-opened immediately after `executeCommandList` ([`nvrhi.h` `ICommandList`][cmdlist-params]).
This is the reverse of NGA's [transient command buffers][c-transient], though the effect for the user
is similar (no allocator lifetime to manage). Multithreaded recording is one command list per thread;
an optional `ICommandListLifetimeTracker` per submitting thread and queue moves
in-flight bookkeeping off the device-wide trackers, _"in a way that is scalable for multithreading"_
([`nvrhi.h`][lifetime-tracker]).

The D3D11 backend's _immediate_ command lists are gone with D3D11: _"command lists must always be
explicitly submitted"_, and `CommandListParameters::enableImmediateExecution` was removed
([README "Migrating from Direct3D 11"][readme]).

**GPU-driven work**: `drawIndirect`, `drawIndexedIndirect`, `drawIndexedIndirectCount`,
`dispatchIndirect`, `dispatchMeshIndirect(Count)` read arguments from the `indirectParams` buffer in
the current state; `dispatchRays` with shader tables; NVAPI/DXR cluster acceleration structures,
opacity micromaps, Shader Execution Reordering and cooperative vectors are exposed as features
([README][readme], [`nvrhi.h`][nvrhi-h]). No execute-indirect with state changes, no work graphs.

---

## Presentation and device lifecycle

**Not provided.** The tutorial is explicit: _"NVRHI does not provide any presentation functions, and
that is left up to the application"_ ([`doc/Tutorial.md`][tut-draw]). Applications create the swap
chain natively and wrap its images with `createHandleForNativeTexture`; Donut's
`DeviceManager_VK.cpp` and its D3D12 sibling are the reference implementations ([Donut][donut]).
Frame pacing, HDR and low-latency modes are therefore outside the RHI.

**Device loss** has no dedicated result type: `waitForIdle` _"returns true if the wait completes
successfully, false if detecting a problem (e.g. device removal)"_ ([`nvrhi.h` `IDevice`][idevice]),
other failures surface through `IMessageCallback`, and Nsight Aftermath crash-dump integration is
built in (`aftermathEnabled`, `getAftermathCrashDumpHelper`). Recovery is recreating the native
device and the NVRHI device over it. **Headless** use is natural, since NVRHI never touches a window.

---

## Portability and hardware floor

Two backends, two desktop OSes, two CPU architectures: D3D12 (Windows SDK 10.0.22621; Agility SDK
features such as enhanced barriers and DXR clusters when present) and Vulkan 1.3 on Windows and Linux,
x64 and ARM64 ([README][readme]). There is no macOS, iOS, Android, WebGPU or console path, and the
D3D11 backend — which the Vulkan-wrappers deep-dive still lists — was removed in
[`9b1d021`][d3d11-removal] on 2026-11-12. Capabilities are queried with
`queryFeatureSupport(Feature, void* info, size)` and `queryFormatSupport`; NVIDIA-only features sit
behind NVAPI on D3D12.

Tile-based mobile GPUs are not a target: there are no load/store-op or subpass/local-read controls
beyond what `FramebufferDesc` and clears imply ([render passes and tile-based GPUs][c-tbdr]).
Software Vulkan (lavapipe, SwiftShader) is not excluded by the code but not documented; this survey did
not run it.

---

## Tooling and validation

The validation layer is an interposing `IDevice` wrapper (`nvrhi::validation::createDevice`) that
checks NVRHI's own state machine and set/layout consistency; the state tracker diagnoses unknown or
violated states; both are described in [`../vulkan/cpp-nvrhi.md` § Error handling][vk-nvrhi-errors].
Cross-API additions: D3D12 NVAPI ray-tracing validation (`enableRayTracingValidation`),
`logBufferLifetime` on both backends, debug names on every `*Desc`, and `beginMarker`/`endMarker`
that lower to PIX/debug-utils labels. Because NVRHI inserts barriers and descriptor writes itself,
RenderDoc/PIX captures show NVRHI's choices rather than the application's; the `natvis` file in
`tools/` helps in Visual Studio.

---

## Overhead

NVRHI's costs are structural and mostly opt-out-able:

| Cost                                    | Where                                                                | Opt-out                                                    |
| --------------------------------------- | -------------------------------------------------------------------- | ---------------------------------------------------------- |
| Atomic refcounts on every handle copy   | `RefCountPtr`, command-list reference lists                          | `trackLiveness = false` on binding sets                    |
| Per-resource state lookup per state set | `std::unordered_map` per command list ([details][vk-nvrhi-overhead]) | permanent states; `setEnableAutomaticBarriers(false)`      |
| State diffing in `set*State`            | compares pipeline, framebuffer, binding arrays, viewports            | none (it is also what saves native calls)                  |
| Binding-set creation                    | one `VkDescriptorPool` per set on Vulkan                             | cache sets (Donut `BindingCache`) or use descriptor tables |
| Upload/scratch chunk pools              | per command list, never shrink                                       | dedicated upload command list, destroyed afterwards        |

The only quantitative comparison found is adversarial and unverified: NRI's README states that NVRHI
at `2e21b39` (2026-10-27) _"was 3–8× slower on the CPU than NRI"_ in NVIDIA's measured workloads
([NRI README][nri-readme]), without publishing them. NVRHI publishes no numbers of its own.

---

## API surface and ergonomics

- **C++17 interfaces only**: pure-virtual classes, `RefCountPtr`, `std::string` debug names,
  `static_vector`, builder-style setters returning `*this`. Ergonomic in C++ — the tutorial's
  draw is a dozen lines — but there is no C ABI.
- **Handle model**: COM-style refcounting with deferred destruction through `runGarbageCollection`
  (_"IMPORTANT: Call this method at least once per frame"_, [`nvrhi.h`][idevice]).
- **Escape hatches** both ways: `getNativeObject`/`getNativeView` out, `createHandleForNativeTexture`/
  `createHandleForNativeBuffer` in.
- **From D**: binding NVRHI would need `extern(C++)` classes mirroring the vtable layout of each
  interface, plus D equivalents for `std::string` and NVRHI's `static_vector` inside every `*Desc`
  struct and for the inline builder methods. D can call C++ virtual methods, so this is possible in
  principle, but it is brittle across compilers and NVRHI versions (the D3D11 removal changed the
  ABI); a thin C shim written in C++ would be the realistic route. Not attempted for this survey.

---

## Strengths

- **Shipped at scale**: the current RTX SDKs and samples, RBDoom3-BFG, and (per the README) earlier
  internal versions under VXGI, WaveWorks, VRWorks and the DLSS SDK; the lowering of
  every feature to D3D12 and Vulkan has been exercised by demanding ray-tracing workloads.
- **Fire-and-forget lifetime**: resources can be created, used and released in local scope; deferred
  destruction is automatic.
- **Graduated control**: automatic barriers by default, with an opt-out ladder down to fully
  manual barriers through the same accumulator.
- **Pre-filled immutable binding sets** make binding cheap at draw time and make sets easy to share
  across threads.
- **Volatile constant buffers and the upload manager** remove the most common per-frame
  boilerplate on both APIs.
- **First-class modern features**: DXR/VK ray tracing with micromaps, clusters and SER, mesh
  shaders, cooperative vectors, SM 6.6 bindless.

## Weaknesses

- **Tracking stops where modern rendering starts**: descriptor tables get no lifetime or barrier
  tracking, so bindless renderers pay the tracked model's costs without its safety.
- **Resource-list, state-bitmask sync only**: no global barriers, no split barriers, conservative
  lowering to `ALL_COMMANDS` on Vulkan ([details][vk-nvrhi-overhead]).
- **Narrow portability**: two APIs, desktop Windows/Linux only, no presentation, no mobile or
  tile-based considerations; D3D11 dropped.
- **Hidden allocation policy**: committed allocations per resource unless the app goes virtual;
  upload pools that never shrink; a descriptor pool per binding set on Vulkan.
- **C++-only API** with STL types in descriptors — hard to bind from other languages.
- **Documentation drift**: the tutorial still mentions "all three GAPI" after D3D11's removal.

---

## Key design decisions and trade-offs

| Decision                                                         | Rationale                                                              | Trade-off                                                                                  |
| ---------------------------------------------------------------- | ---------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| Automatic per-command-list state tracking, optional              | Correct by default; parallel recording without a global state database | Per-use hash lookups; cross-list hints (`keepInitialState`, permanent states) still needed |
| COM refcounting + deferred destruction                           | "Fire and forget" resource lifetimes; safe local-scope usage           | Atomic refcount traffic; `runGarbageCollection` must be pumped                             |
| Own binding model: immutable layouts + pre-filled immutable sets | Cheap binds; one model across root signatures and descriptor sets      | Expensive set creation; caches needed above it; diverges from both native models           |
| Bindless via descriptor tables with no tracking                  | Tracking thousands of entries per draw is unaffordable                 | Safety disappears exactly for bindless resources; permanent states become mandatory        |
| Volatile constant buffers                                        | D3D11-style constant updates on explicit APIs                          | Vulkan needs a predicted `maxVersions`; another hidden ring per buffer                     |
| Fat reusable command lists with upload/scratch managers          | No allocator bookkeeping for users                                     | Pools grow monotonically; memory policy hidden in the command list                         |
| No device, queue or swap-chain creation                          | Integrates with any engine's native setup; headless for free           | Every app re-implements presentation (Donut's `DeviceManager`)                             |
| D3D12/Vulkan only (D3D11 removed 2026-11-12)                     | Focus on modern APIs and NVIDIA SDK needs                              | No macOS/mobile/web; an ABI break for existing D3D11 users                                 |

### NRI vs NVRHI

Both are NVIDIA's, both MIT, both wrap D3D12 and Vulkan; they disagree on nearly everything else.

| Dimension     | [NRI](./nri.md)                                                       | NVRHI                                                               |
| ------------- | --------------------------------------------------------------------- | ------------------------------------------------------------------- |
| Tier          | thin cross-API layer — "a Graphics API, not RHI!"                     | tracked cross-API RHI                                               |
| ABI           | C-compatible function tables                                          | C++ virtual interfaces                                              |
| Lifetime      | explicit `Destroy*`, app-managed                                      | refcounted, deferred destruction                                    |
| Barriers      | explicit, enhanced-barrier style, global + buffer + texture lists     | automatic per-resource state tracking, optional manual mode         |
| Binding       | root-signature-shaped layouts, descriptor pools/sets, descriptor heap | immutable layouts + pre-filled sets; descriptor tables for bindless |
| True bindless | `NRIDescriptorHeap` (SM 6.6, `VK_EXT_descriptor_heap`)                | SM 6.6 via mutable descriptors; untracked descriptor tables         |
| Uploads       | optional `NRIStreamer`/`NRIHelper` extensions                         | built into command lists (`writeBuffer`, volatile CBs)              |
| Presentation  | `NRISwapChain` with Reflex, present timing, HDR                       | none                                                                |
| Backends      | D3D12, Vulkan, D3D11, WebGPU, Metal 4, NONE                           | D3D12, Vulkan                                                       |
| Allocation    | VK-style or D3D12-style, VMA/D3D12MA optional                         | committed per resource, or virtual + `IHeap` placement              |

---

## Relevance to sparkles

- **Borrow the opt-out ladder, not the default.** For `sparkles:ui-vulkan`'s 2D canvas a tracked
  layer would be convenient, but NVRHI shows that tracking costs CPU on every state set and still
  leaves bindless untracked; a D RHI aimed at NGA-style bindless rendering should start explicit
  (global barriers, as in [NRI](./nri.md)) and offer tracking, if at all, as a debug/validation mode.
- **Borrow volatile constants and the upload manager as a library feature**, not a command-list
  feature: a per-frame ring in `sparkles:vulkan` (with ReBAR/UMA where available) gives the same
  ergonomics without hiding pool growth.
- **Borrow pre-filled immutable binding objects** for the non-bindless path — cheap binds and
  thread-shareable — but avoid one descriptor pool per set.
- **Avoid** the C++-only, STL-in-descriptor surface: a D RHI should expose a C-compatible core so
  tools and tests (and ImportC consumers) can reach it.
- **Avoid** leaving presentation out: sparkles' `libs/wsi` already owns windows across Wayland, X11,
  AppKit/MoltenVK, Win32 and Android; the RHI should own the swap chain on top of it.

See also [the sparkles baseline](./sparkles-baseline.md) and the [comparison](./comparison.md).

---

## Sources

- [NVIDIA-RTX/NVRHI — repository at the surveyed revision][repo] · [README][readme]
- [`doc/ProgrammingGuide.md`][pg] · [`doc/Tutorial.md`][tut] · [`doc/memory-queries.md`][memq]
- [`include/nvrhi/nvrhi.h`][nvrhi-h] · [`d3d12.h`][d3d12-h] · [`vulkan.h`][vulkan-h] · [`validation.h`][validation-h] · [`utils.h`][utils-h] · [`nvrhiHLSL.h`][hlsl-h] · [`common/resource.h`][resource-h]
- [`src/vulkan/vulkan-allocator.cpp`][vk-alloc] · [`src/vulkan/vulkan-resource-bindings.cpp`][vk-bindset] · [`src/vulkan/vulkan-graphics.cpp`][vk-setgfx]
- [`src/d3d12/d3d12-state-tracking.cpp`][d3d12-st] · [`src/d3d12/d3d12-graphics.cpp`][d3d12-vcb]
- Commits: [D3D11 removal `9b1d021`][d3d11-removal] · [enhanced barriers `8e8c36e`][eb-commit] · [barrier-bits fix `3da8ca0`][eb-fix]
- [Donut framework][donut] · [Donut `BindingCache.cpp`][donut-bindingcache] · [Donut `ShaderFactory.cpp`][donut-shaderfactory]
- [ShaderMake][shadermake] · [RTXMU][rtxmu]
- [NRI README (the 3–8× claim)][nri-readme]
- Related: [NVRHI as a Vulkan wrapper][vk-nvrhi] · [NRI](./nri.md) · [No Graphics API][nga] · [wgpu](./wgpu.md) · [Concepts][c-rhi] · [Index](./index.md)

<!-- References -->

[repo]: https://github.com/NVIDIA-RTX/NVRHI/tree/648f745142a929a1a61c91799a3be1f6969bbcf8
[readme]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/README.md
[pg]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/doc/ProgrammingGuide.md
[tut]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/doc/Tutorial.md
[tut-draw]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/doc/Tutorial.md#L256-L297
[memq]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/doc/memory-queries.md
[nvrhi-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h
[nvrhi-limits]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L74-L81
[bufferdesc]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L756-L800
[resourcetype]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L1987-L2006
[bindless-desc]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L2125-L2150
[cmdlist-params]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L3261-L3332
[lifetime-tracker]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L3289-L3307
[idevice]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhi.h#L3789-L3926
[d3d12-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/d3d12.h
[d3d12-desc]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/d3d12.h#L118-L158
[vulkan-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/vulkan.h
[validation-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/validation.h
[utils-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/utils.h
[hlsl-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/nvrhiHLSL.h
[resource-h]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/include/nvrhi/common/resource.h
[vk-alloc]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/src/vulkan/vulkan-allocator.cpp#L47-L60
[vk-bindset]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/src/vulkan/vulkan-resource-bindings.cpp#L316-L350
[vk-setgfx]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/src/vulkan/vulkan-graphics.cpp#L540-L600
[vk-beginrendering]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/src/vulkan/vulkan-graphics.cpp#L496-L521
[d3d12-st]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/src/d3d12/d3d12-state-tracking.cpp#L186-L294
[d3d12-vcb]: https://github.com/NVIDIA-RTX/NVRHI/blob/648f745142a929a1a61c91799a3be1f6969bbcf8/src/d3d12/d3d12-graphics.cpp#L527-L539
[d3d11-removal]: https://github.com/NVIDIA-RTX/NVRHI/commit/9b1d02198ec8a5da764c08e8ea877d8f8669c170
[eb-commit]: https://github.com/NVIDIA-RTX/NVRHI/commit/8e8c36e37558acec333204619b95d9d2fcdc4a79
[eb-fix]: https://github.com/NVIDIA-RTX/NVRHI/commit/3da8ca07a20eb7b5c583556a0f5b5f3652fb1af0
[donut]: https://github.com/NVIDIA-RTX/Donut/tree/6feeeb6614e82397e0386b8c205bd6cb86ba67b4
[donut-bindingcache]: https://github.com/NVIDIA-RTX/Donut/blob/6feeeb6614e82397e0386b8c205bd6cb86ba67b4/src/engine/BindingCache.cpp
[donut-shaderfactory]: https://github.com/NVIDIA-RTX/Donut/blob/6feeeb6614e82397e0386b8c205bd6cb86ba67b4/src/engine/ShaderFactory.cpp
[shadermake]: https://github.com/NVIDIA-RTX/ShaderMake/tree/d7550f0fc69e724461eafbb0462467f2bec1b708
[rtxmu]: https://github.com/NVIDIA-RTX/RTXMU/tree/3167d8187144d0cedbbe77e60e92a1d6147d9500
[nri-readme]: https://github.com/NVIDIA-RTX/NRI/blob/b42df21708d398399bf080ba990813fd95a6128a/README.md
[vk-nvrhi]: ../vulkan/cpp-nvrhi.md
[vk-nvrhi-sync]: ../vulkan/cpp-nvrhi.md#synchronization-safety
[vk-nvrhi-overhead]: ../vulkan/cpp-nvrhi.md#overhead--escape-hatches
[vk-nvrhi-errors]: ../vulkan/cpp-nvrhi.md#error-handling--validation-integration
[nga]: ./no-graphics-api/index.md
[sl-dxc]: ../shading-languages/dxc.md
[c-rhi]: ./concepts.md#render-hardware-interface-rhi
[c-tiers]: ./concepts.md#abstraction-tiers
[c-gpu-ptr]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-root]: ./concepts.md#root-arguments
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-dynamic]: ./concepts.md#dynamic-state
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-tracking]: ./concepts.md#automatic-state-tracking
[c-rendergraph]: ./concepts.md#render-graphs
[c-transient]: ./concepts.md#transient-command-buffers
[c-tbdr]: ./concepts.md#render-passes-and-tile-based-gpus
[c-xcomp]: ./concepts.md#shader-cross-compilation
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
