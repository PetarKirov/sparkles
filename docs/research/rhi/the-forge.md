# The Forge (C99 / C++, Common_3 renderer)

A thin, explicit cross-API layer from a porting studio: one C-style header over Direct3D 12,
Vulkan, Metal and (under NDA) PlayStation, Xbox and Switch, compiled for exactly one backend
per build, with explicit resource-list barriers and a shader language (FSL) built around
frequency-based resource tables.

| Field                 | Value                                                                                                                                                                                        |
| --------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Language**          | Renderer runtime in C99 (`Direct3D12.c`, `Vulkan.c`) and Objective-C++ (`MetalRenderer.mm`); framework and resource loader in C++; FSL compiler in Python 3                                  |
| **License**           | Apache 2.0 for PC, Apple, Android, Steam Deck and Quest ([`LICENSE`][license]); console backends require a commercial license ([`README.md`][readme])                                        |
| **Repository**        | [ConfettiFX/The-Forge][repo] (GitHub, frozen at Release 1.63 + README); development "Continued on" [codeberg.org/The-Forge][codeberg] since Release 1.64                                     |
| **Documentation**     | [`README.md`][readme] release notes (the de-facto changelog); the FSL Programming Guide on the project wiki; the headers themselves                                                          |
| **Key authors**       | Wolfgang Engel and The Forge Interactive Inc. (formerly Confetti)                                                                                                                            |
| **Category**          | `thin cross-API layer` ([tiers](./concepts.md#abstraction-tiers))                                                                                                                            |
| **Backends**          | D3D12 (Windows, Xbox), Vulkan 1.1 (Android, Linux/Steam Deck, Quest, Switch), Metal (macOS, iOS); PS4/PS5 native (NDA). D3D11 removed in 1.61; GLES 2 and runtime API switch removed in 1.59 |
| **Hardware floor**    | Windows 10/11 + D3D12 (feature level 11_0 accepted), Vulkan 1.1 + descriptor indexing, macOS 11 / iOS 14.1 ([`README.md`][readme], [`VulkanConfig.h`][vk-config])                            |
| **Revision surveyed** | `cd5046893faba2dc7869243873bf01f02a6f0df9` (2026-08-27, GitHub mirror); Codeberg tip `5abcdd969d` (2026-08-28) and Release 1.64 (2026-08-12) read from the web, not cloned                   |

> [!WARNING]
> The GitHub repository is no longer the development home. Its README says Release 1.64 is
> "Continued on https://codeberg.org/The-Forge", and the Codeberg README dates 1.64 to
> 2026-08-12 with UI (Nuklear replacing Dear ImGui), Switch 2, HoloLens 2 and editor news —
> nothing about the renderer API ([Codeberg repository][codeberg-repo], fetched 2026-12-11).
> Everything below is read from the GitHub snapshot.

---

## Overview

### What it solves

The Forge is the rendering layer of a services company that ports games (the README lists
Starfield, Hades, Star Wars: Bounty Hunter and Warzone Mobile work) to every platform,
including consoles. Its renderer interface, [`Common_3/Graphics/Interfaces/IGraphics.h`][igraphics],
exposes D3D12-shaped concepts — queues, command pools, descriptor sets, pipelines, explicit
barriers, resource heaps with placement — in one C header whose structs carry a
per-backend native payload. Alongside it ship a resource loader, the FSL shader translator, a
GPU configuration database, and the Triangle Visibility Buffer sample that the company uses
as its reference GPU-driven renderer.

### Design philosophy

The team's stance is practical and outspoken. On moving the runtime to C99 (Release 1.62,
2025-02-27):

> "Our quest to move as much code to C99 as possible is motivated by the idea that small
> teams deal better with a C99 code base." — [`README.md`][readme]

On shading languages (Release 1.61, 2025-02-13):

> "a shader language should mimic the memory access patterns of a GPU and guide the user
> towards the "best and most performant" results." — [`README.md`][readme]

And on dropping Vulkan as a Windows runtime (Release 1.59, 2024-09-06):

> "it became apparent that the best option to ship a PC / Windows game is DirectX 12. The main
> reason is the reduced QA effort and reliability." — [`README.md`][readme]

The resulting design choices: one native API per platform, no runtime backend switch, no
legacy backends, explicit synchronization, and binding layouts fixed per update frequency.

## How it works

The interface is a single header (2,961 lines) of C structs, enums and free functions, with
its function declarations wrapped in `extern "C"` when compiled as C++. Backends are separate translation units guarded by
`#ifdef VULKAN` / `DIRECT3D12` / `METAL` / `ORBIS` / `PROSPERO`, each defining the same
function names (`cmdDraw` appears once per backend in `Direct3D12.c`, `Vulkan.c` and
`MetalRenderer.mm`). There is no dispatch table: the 1.59 notes record "Removed API Switch from
the Run-time" ([`README.md`][readme]). Buffers and textures are created through
`IResourceLoader.h` (`addResource`, `beginUpdateResource`/`endUpdateResource`), which owns
upload queues and sync tokens ([`IResourceLoader.h`][resloader]).

A frame from the first unit test, abridged
([`01_Transformations.cpp`][ut01-frame]):

```cpp
acquireNextImage(pRenderer, pSwapChain, pImageAcquiredSemaphore, NULL, &swapchainImageIndex);
resetCmdPool(pRenderer, elem.pCmdPool);
Cmd* cmd = elem.pCmds[0];
beginCmd(cmd);
RenderTargetBarrier barriers[] = {
    { pRenderTarget, RESOURCE_STATE_PRESENT, RESOURCE_STATE_RENDER_TARGET },
};
cmdResourceBarrier(cmd, 0, NULL, 0, NULL, 1, barriers);
BindRenderTargetsDesc bindRenderTargets = {};
bindRenderTargets.mRenderTargetCount = 1;
bindRenderTargets.mRenderTargets[0] = { pRenderTarget, LOAD_ACTION_CLEAR };
bindRenderTargets.mDepthStencil = { pDepthBuffer, LOAD_ACTION_CLEAR };
cmdBindRenderTargets(cmd, &bindRenderTargets);
cmdBindPipeline(cmd, pSkyBoxDrawPipeline);
cmdBindDescriptorSet(cmd, 0, pDescriptorSetTexture);
cmdBindDescriptorSet(cmd, gFrameIndex, pDescriptorSetUniforms);
cmdBindVertexBuffer(cmd, 1, &pSkyBoxVertexBuffer, &skyboxVbStride, NULL);
cmdDraw(cmd, 36, 0);
cmdBindRenderTargets(cmd, NULL);
barriers[0] = { pRenderTarget, RESOURCE_STATE_RENDER_TARGET, RESOURCE_STATE_PRESENT };
cmdResourceBarrier(cmd, 0, NULL, 0, NULL, 1, barriers);
endCmd(cmd);
queueSubmit(pGraphicsQueue, &submitDesc);
queuePresent(pGraphicsQueue, &presentDesc);
```

---

## Resources and memory

- **Objects, transparent ones.** `Buffer`, `Texture`, `RenderTarget` are structs whose
  layout the application sees, with a `mDx` / `mVk` / Metal / console payload under `#if`.
  `Buffer` is one cache line by assertion (`COMPILE_ASSERT(sizeof(Buffer) == 8 *
sizeof(uint64_t))`), and its size field is a 32-bit bitfield (`uint64_t mSize : 32`),
  i.e. 4 GiB per buffer ([`IGraphics.h`][igraphics-buffer]).
- **Allocation** goes through D3D12MA on D3D12 and VMA on Vulkan; the Metal backend uses a
  VMA-shaped allocator too (`struct VmaAllocation_T* pAllocation` in the Metal payload,
  `MetalMemoryAllocatorImpl.h`). The README credits both allocators ([`README.md`][readme]).
- **Placement and aliasing** are public: `addResourceHeap(ResourceHeapDesc)` creates a heap,
  and `BufferDesc::pPlacement` / texture placements take a `ResourcePlacement { pHeap, mOffset }`;
  `getResourceSizeAlign` returns size and alignment first ([`IGraphics.h`][igraphics-heap],
  [`IResourceLoader.h`][resloader]). This is the D3D12 placed-resource model, not
  [GPU pointers](./concepts.md#gpu-pointers-buffer-device-address).
- **Mapping.** `ResourceMemoryUsage` is VMA's vocabulary (`GPU_ONLY`, `CPU_ONLY`,
  `CPU_TO_GPU`, `GPU_TO_CPU`); CPU-visible buffers are persistently mapped at
  `Buffer::pCpuMappedAddress`. The D3D12 payload caches `mGpuAddress`
  (`D3D12_GPU_VIRTUAL_ADDRESS`), but no backend-neutral GPU address is exposed.
- **Uploads** go through the resource loader's copy queue and staging rings
  (`beginUpdateResource` gives a mapped pointer; `flushResourceUpdates` returns the semaphore
  the frame's submit must wait on, as in the excerpt above). `GpuDesc` carries
  `UMASupportFlags` for unified-memory devices ([`IGraphics.h`][igraphics]). See
  [upload paths](./concepts.md#upload-paths-rebar-uma-staging).

## Binding model

- **Descriptor sets with a fixed frequency.** `DescriptorSetDesc { mIndex, mMaxSets, ... }`
  creates a set of `mMaxSets` copies; `updateDescriptorSet(renderer, index, set, count,
DescriptorData*)` writes copy `index`; `cmdBindDescriptorSet(cmd, index, set)` binds it
  ([`IGraphics.h`][igraphics-api]). Per-frame data is bound as `cmdBindDescriptorSet(cmd,
gFrameIndex, ...)`.
- **One root signature for everything.** FSL 2 (Release 1.61) replaced per-shader root
  signatures with "a unified shader resource table that is shared between FSL and C++",
  so that "in best case only one or two need to be used for a game" ([`README.md`][readme]).
  The default D3D12 root signature is four unbounded descriptor tables, one per update
  frequency (`SET_Persistent` 0, `SET_PerFrame` 1, `SET_PerBatch` 2, `SET_PerDraw` 3), plus a
  sampler table and eleven static samplers in `space100` ([`defaults.h`][fsl-defaults]).
  `PipelineDesc` no longer names a root signature at all on D3D12; Vulkan passes
  `DescriptorSetLayoutDesc` lists ([`IGraphics.h`][igraphics-pipeline]).
- **Shader resource tables (SRT)** are declared once in a header shared by shaders and C++
  (`BEGIN_SRT_SET(Persistent) … DECL_BUFFER(...) … END_SRT_SET(Persistent)`); on the C++ side
  the same macros expand to structs that compute descriptor offsets
  ([`fsl_srt.h`][fsl-srt], [`d3d12_srt.h`][fsl-d3d12-srt]). From the Visibility Buffer 2 sample
  ([`PersistentSet.h`][vb2-persistent]):

  ```hlsl
  BEGIN_SRT_SET(Persistent)
      DECL_BUFFER(Persistent, ByteBuffer, gVertexPositionBuffer)
      DECL_BUFFER(Persistent, ByteBuffer, gIndexDataBuffer)
      DECL_ARRAY_TEXTURES(Persistent, Tex2D(float4), gdiffuseMaps, MAX_TEXTURE_UNITS)
  END_SRT_SET(Persistent)
  ```

- **Bindless is "descriptor indexing" over arrays in those tables.** The Vulkan backend
  enables `VK_EXT_descriptor_indexing` under the comment "Bindless & Non Uniform access
  Extensions" and lists `VK_KHR_buffer_device_address` as "Required by raytracing and the new
  bindless descriptor API if we use it in future" ([`Vulkan.c`][vk-ext]); `DescriptorData`
  updates "the 6th entry in a bindless texture descriptor" via `mArrayOffset`
  ([`IGraphics.h`][igraphics-descdata]). FSL's Vulkan generator wraps indices in
  `nonuniformEXT` when supported ([`generators/vulkan.py`][fsl-vk-gen]). Texture arrays are
  sized by the application (`MAX_TEXTURE_UNITS`), not a global heap. See
  [bindless and descriptor heaps](./concepts.md#bindless-and-descriptor-heaps).
- **Root constants**: `MAX_PUSH_CONSTANTS_32BIT_COUNT = 16` (64 bytes)
  ([`IGraphics.h`][igraphics]). See [root arguments](./concepts.md#root-arguments).

## Pipelines and shaders

- **PSO.** `GraphicsPipelineDesc` = shader program, vertex layout, blend/depth/rasterizer
  state, color formats, sample count, depth format, topology, plus flags for indirect command
  buffers, foveation and sample locations ([`IGraphics.h`][igraphics-pipeline]). Viewport,
  scissor and stencil reference are the only command-buffer state. `PipelineCache` wraps native
  caches; `addPipelineStats` returns disassembly where available. Work-graph pipelines
  (`WorkgraphPipelineDesc`, `cmdDispatchWorkgraph`) are behind `ENABLE_WORKGRAPH` (Release
  1.60).
- **FSL** is a superset of HLSL translated by a Python tool
  ([`Common_3/Tools/ForgeShadingLanguage`][fsl-tool], 3,324 lines of Python) into HLSL for
  DXC, GLSL for `glslangValidator`, and MSL for `xcrun metal`; console generators live in the
  NDA trees and Xbox uses the GDK's `dxc` ([`compilers.py`][fsl-compilers]). The Vulkan target
  emits `#version 450` GLSL and a SPIR-V target env chosen from the requested features
  (`spirv1.0`/`1.3`/`1.4`). See [shader cross-compilation](./concepts.md#shader-cross-compilation)
  and [../shading-languages/](../shading-languages/index.md).
- **Reflection** is produced at build time by the native compilers and loaded with the
  binary (`IShaderReflection.h`); binding is by SRT offsets, not names.

## Synchronization

- **Explicit, per-resource, application-tracked.** `cmdResourceBarrier(cmd, nBuf,
BufferBarrier*, nTex, TextureBarrier*, nRt, RenderTargetBarrier*)` with `mCurrentState` and
  `mNewState` supplied by the caller; `TextureBarrier` adds subresource (mip/layer), queue
  acquire/release and `mBeginOnly`/`mEndOnly` split-barrier bits
  ([`IGraphics.h`][igraphics-barriers]). `ResourceState` is the D3D12 state bitmask
  ([`IGraphics.h`][igraphics-states]). No state is tracked for the application.
- **Backends collapse the lists.** The Vulkan backend ORs every buffer barrier into a single
  `VkMemoryBarrier` plus combined stage masks, emits image barriers only for textures, and
  issues one `vkCmdPipelineBarrier` ([`Vulkan.c`][vk-barrier]). The Metal backend ignores the
  resources entirely and records only which classes were touched:
  `pCmd->pQueue->mBarrierFlags |= BARRIER_FLAG_BUFFERS` / `_TEXTURES` / `_RENDERTARGETS`
  ([`MetalRenderer.mm`][mtl-barrier]). Split barriers (`mBeginOnly`/`mEndOnly`) are implemented
  only in the D3D12 backend ([`Direct3D12.c`][d3d12-split]). In practice the API is
  [resource lists](./concepts.md#barriers-resource-lists-vs-global), the implementations are
  mostly global barriers — evidence for the [No Graphics API](./no-graphics-api/index.md)
  argument that per-resource barriers buy little on current hardware.
- **Image layouts** are derived from `ResourceState` in the Vulkan backend
  ([image layouts](./concepts.md#image-layouts)).
- **Fences and semaphores** are binary: `Fence` wraps `VkFence` / `ID3D12Fence`+value /
  `dispatch_semaphore_t`; `Semaphore` is emulated with fences on D3D12 ("DirectX12 does not
  have a concept of semaphores"; [`IGraphics.h`][igraphics-fence]). No
  [timeline semaphore](./concepts.md#timeline-semaphores) is exposed.
- **No render graph** in the public tree.

## Commands and submission

- **Pools and command buffers.** `initCmdPool` / `initCmd` / `resetCmdPool`; a
  `GpuCmdRing` helper cycles pool + command buffers + fence per frame in flight (excerpt
  above). Command buffers are reused, not [transient](./concepts.md#transient-command-buffers).
- **Multithreaded recording**: one pool per thread, multiple `Cmd`s per `queueSubmit`
  (`03_MultiThread` unit test).
- **Queues**: `QUEUE_TYPE_GRAPHICS`, `TRANSFER`, `COMPUTE`, with priorities; texture
  barriers carry queue-ownership transfer bits.
- **Render passes** are implicit: `cmdBindRenderTargets(BindRenderTargetsDesc)` with load/store
  actions and optional MSAA resolve; `cmdBindRenderTargets(cmd, NULL)` ends the pass. There is
  no subpass API. See [render passes](./concepts.md#render-passes-and-tile-based-gpus).
- **GPU-driven.** `cmdExecuteIndirect(cmd, IndirectArgumentType, maxCount, argBuffer, offset,
counterBuffer, counterOffset)` covers draw, indexed draw and dispatch with a count buffer;
  Metal maps it to indirect command buffers (`mSupportIndirectCommandBuffer`). The **Triangle
  Visibility Buffer** is the flagship: TVB 1.0 filters triangles in compute, compacts draws,
  writes triangle IDs, then shades "everything with one regular draw call"; TVB 2.0 (Release
  1.57, 2024-05-08) "doesn't use draw calls anymore to fill the depth and visibility buffer"
  — two compute passes bin and rasterize triangles into a 64-bit visibility buffer
  ([`README.md`][readme]; `BinRasterizer.comp.fsl`, `gVisibilityBuffer` as `Buffer(uint64_t)`
  in [`PerFrameSet.h`][vb2-perframe]). Vertex data is pulled from `ByteBuffer`s, not vertex
  buffers. TVB 2.0 initially supported only "Windows D3D12, PS4/5, XBOX, and macOS / iOS".

## Presentation and device lifecycle

- **Swapchain** via `addSwapChain`, `acquireNextImage` (signals a semaphore and/or fence),
  `queuePresent`; `getSupportedSwapchainFormat(…, ColorSpace)` picks HDR/sRGB formats;
  `toggleVSync` recreates the chain.
- **Device loss is handled as an application reset.** On D3D12, a failed present queries
  `GetDeviceRemovedReason`, sleeps five seconds "to allow the driver to come back online",
  and calls `requestReset` with `RESET_TYPE_DEVICE_LOST`
  ([`Direct3D12.c`][d3d12-reset], [`IOperatingSystem.h`][os-reset]); the app framework tears
  down and re-creates the renderer. DRED breadcrumbs and page-fault data are logged in debug.
  On Vulkan, `VK_ERROR_DEVICE_LOST` triggers a `VK_EXT_device_fault` report
  ([`Vulkan.c`][vk-device-lost]). `cmdWriteMarker` provides GPU breadcrumbs (Release 1.56). See
  [device loss](./concepts.md#device-loss).
- **Headless** use is not a documented mode; the framework assumes a window.

## Portability and hardware floor

- **One backend per build**, chosen by platform: D3D12 on Windows and Xbox, Vulkan on
  Android, Linux/Steam Deck, Quest and Switch, Metal on Apple, AGC/GNM on PlayStation.
  Vulkan on Windows is "not officially supported" any more ([`README.md`][readme]).
- **Vulkan target** is `VK_API_VERSION_1_1` ([`VulkanConfig.h`][vk-config]) plus extensions
  (descriptor indexing, maintenance3, draw-indirect-count, 64-bit atomics, ray query, device
  fault, …) probed at startup.
- **Capabilities** are a `GpuDesc` filled per backend and a data-driven GPU configuration
  database (`gpu.data` / `GPUCfg`, Releases 1.54–1.62) that sets quality presets and scene
  resolution per vendor/model.
- **Consoles shape the API.** Every public struct reserves an `OrbisX` / `ProsperoX` member
  included from `../../../PS4/...` and `../../../Prospero/...` paths that do not exist in the
  public tree ([`IGraphics.h`][igraphics]); the D3D12 payload has `#if defined(XBOX)`
  branches. That is why handles are transparent structs and why the API keeps D3D12-like
  explicit placement and states: it has to be implementable on GNM/AGC without a tracker.
- **Mobile**: Android and Quest are first-class (Warzone Mobile; "making sure mobile is the
  first class citizen", Release 1.61), with Swappy frame pacing (1.56). No subpass API, so
  tile-memory reuse relies on load/store actions.
- **Software rasterizers** (lavapipe, SwiftShader, WARP): not supported or tested as far as
  the tree shows.

## Tooling and validation

- No validation layer of its own: debug builds enable D3D12 debug/DRED and Vulkan validation,
  with debug names (`setBufferName`, …) and markers (`cmdBeginDebugMarker`).
- GPU profiler and pipeline-statistics queries are built in (`cmdBeginGpuTimestampQuery`,
  `QueryPool`), and `addPipelineStats` exposes shader statistics.
- Shader hot reload through a "ReloadServer" tool (`Common_3/Tools/ReloadServer`).

## Overhead

- No published per-draw CPU numbers in the tree. The design minimizes CPU work by construction:
  no state tracking, no hashing on bind, cache-line-sized handle structs, one root signature
  so pipeline switches do not rebind tables, and GPU-driven rendering that reduces draw count.
- The costs it leaves to the user: hand-written barrier states (a wrong `mCurrentState` is
  silent outside validation layers), and descriptor-set copies per frame in flight.

## API surface and ergonomics

- **Size.** `wc -l Common_3/Graphics/Interfaces/IGraphics.h` = 2,961 lines (plus `IRay.h`
  175 and `IShaderReflection.h` 166); `IResourceLoader.h` adds 632. Backends:
  `Direct3D12.c` 6,650, `Vulkan.c` 9,627, `MetalRenderer.mm` 6,004 lines.
- **Handle model.** Raw pointers to transparent structs, `add*`/`remove*` or `init*`/`exit*`
  pairs, no reference counting.
- **C ABI**: the renderer header is C, but the struct layouts depend on the build's backend
  `#define`s (`#if defined(VULKAN)` members), so a binding is per backend, not per platform.
  The resource loader header uses C++ default arguments and overloads (`addResource` ×3,
  `removeResource` ×5), so it is not C-callable as is.
- **Binding from D.** `IGraphics.h` is bindable with ImportC or a generated binding once a
  backend is fixed; the per-backend payloads would leak `VkBuffer`/`ID3D12Resource` into D.
  No D binding was found (web search, 2026-12-11). FSL itself is not reusable from D-written
  shaders.

## Strengths

- **Shipped at scale on every platform, consoles included**; the API is what survives
  porting to GNM/AGC, NVN and Xbox.
- **Small, explicit, C-style surface** (~3k header lines) with no hidden tracking cost.
- **Frequency-based single root signature** shared between C++ and shaders through SRT
  headers — one source of truth for layouts.
- **Strong GPU-driven reference** (Triangle Visibility Buffer 1.0/2.0, compute rasterization,
  vertex pulling).
- **Pragmatic device-loss handling** (reset path, DRED, device-fault reports, breadcrumbs).

## Weaknesses

- **Development moved off GitHub**; the public mirror is a snapshot and release notes are the
  only changelog.
- **Consoles leak into the public API** (transparent structs with NDA payloads), and the C ABI
  changes with the backend define.
- **Barrier API promises more precision than the backends use** (global barriers on
  Vulkan buffers, class flags on Metal), while still forcing the caller to know both states.
- **No timeline semaphores, no GPU pointers, no global descriptor heap** — older than the
  model [No Graphics API](./no-graphics-api/index.md) argues for.
- **FSL is a Python transpiler over a macro language**; tooling, error messages and editor
  support are those of generated HLSL/GLSL/MSL.
- **Linux is a Steam Deck target**, not a desktop-Linux focus; no headless or software
  rasterizer story.

## Key design decisions and trade-offs

| Decision                                           | Rationale                                                               | Trade-off                                                                    |
| -------------------------------------------------- | ----------------------------------------------------------------------- | ---------------------------------------------------------------------------- |
| One native API per platform, compile-time backend  | Less QA, no dispatch cost, platform-specific fields directly in structs | No runtime fallback (e.g. Vulkan → GL); per-backend ABI                      |
| C99 runtime                                        | "small teams deal better with a C99 code base"                          | Fewer abstractions for safety; manual lifetimes                              |
| Explicit barriers with caller-supplied states      | No tracker; maps 1:1 to D3D12 and consoles                              | Caller bookkeeping; Vulkan/Metal backends discard most of the precision      |
| Unified frequency-based root signature (FSL 2 SRT) | Few root signatures, cheap pipeline switches, shared C++/shader layout  | Fixed four-frequency model; arrays sized up front                            |
| Own shading language (FSL) over native compilers   | Target consoles' native compilers; guide memory-access patterns         | Python transpiler and macro dialect to learn; not portable outside The Forge |
| Drop D3D11, GLES 2 and Vulkan-on-Windows           | Focus effort on platforms that ship                                     | Narrower hardware reach than Diligent or LLGL                                |
| Visibility buffer as the reference renderer        | Bandwidth savings, few draws, GPU-driven culling                        | Depends on 64-bit atomics and storage-buffer limits that some mobiles lack   |

## Relevance to sparkles

- **Borrow the frequency-ordered single layout.** A D RHI can fix descriptor sets by
  frequency (persistent / per-frame / per-batch / per-draw) and generate both the D-side
  offsets and the shader declarations from one D type, the way FSL's SRT headers do — but at
  compile time, from the D shader source sparkles already compiles to SPIR-V.
- **Take the barrier evidence seriously.** The Forge's own Vulkan and Metal backends reduce
  resource-list barriers to global barriers; `libs/vulkan` can start with stage-mask barriers
  plus image-layout transitions and add per-resource detail only where measured.
- **Avoid transparent per-backend structs** in a public D API; keep native handles behind an
  opaque handle so the ABI does not change with the backend.
- **Device-loss as reset** (tear down and re-create the renderer) is a realistic recovery
  model for `libs/ui-vulkan`'s canvas, together with `VK_EXT_device_fault` logging.

## Sources

- [ConfettiFX/The-Forge on GitHub (snapshot)][repo] · [Codeberg organization][codeberg] · [Codeberg repository (Release 1.64)][codeberg-repo]
- [`README.md` — platform list, release notes 1.54–1.63, Visibility Buffer write-up][readme] · [`LICENSE`][license]
- [`Common_3/Graphics/Interfaces/IGraphics.h` — the renderer interface][igraphics]
- [`Common_3/Resources/ResourceLoader/Interfaces/IResourceLoader.h`][resloader]
- [`Common_3/Graphics/FSL/defaults.h`][fsl-defaults] · [`fsl_srt.h`][fsl-srt] · [`d3d12_srt.h`][fsl-d3d12-srt]
- [`Common_3/Tools/ForgeShadingLanguage/`][fsl-tool] · [`compilers.py`][fsl-compilers] · [`generators/vulkan.py`][fsl-vk-gen]
- [`Common_3/Graphics/Vulkan/Vulkan.c` — barriers, extensions, device fault][vk-barrier] · [`VulkanConfig.h`][vk-config]
- [`Common_3/Graphics/Direct3D12/Direct3D12.c` — split barriers, device-removed reset][d3d12-reset]
- [`Common_3/Graphics/Metal/MetalRenderer.mm` — barrier flags][mtl-barrier]
- [`Common_3/OS/Interfaces/IOperatingSystem.h` — reset types][os-reset]
- [`Examples_3/Unit_Tests/src/01_Transformations/01_Transformations.cpp`][ut01-frame]
- [`Examples_3/Visibility_Buffer2/src/Visibility_Buffer.cpp`][vb2] · [`PersistentSet.h`][vb2-persistent] · [`PerFrameSet.h`][vb2-perframe]
- Related: [NRI](./nri.md) · [Diligent](./diligent.md) · [LLGL](./llgl.md) · [Comparison](./comparison.md) · [No Graphics API](./no-graphics-api/index.md)

<!-- References -->

[repo]: https://github.com/ConfettiFX/The-Forge/tree/cd5046893faba2dc7869243873bf01f02a6f0df9
[codeberg]: https://codeberg.org/The-Forge
[codeberg-repo]: https://codeberg.org/The-Forge/The-Forge
[readme]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/README.md
[license]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/LICENSE
[igraphics]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h
[igraphics-states]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L153-L183
[igraphics-barriers]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L642-L683
[igraphics-heap]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L819-L910
[igraphics-buffer]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L953-L1016
[igraphics-descdata]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L1309-L1360
[igraphics-fence]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L1602-L1640
[igraphics-pipeline]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L1941-L2035
[igraphics-api]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Interfaces/IGraphics.h#L2819-L2961
[resloader]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Resources/ResourceLoader/Interfaces/IResourceLoader.h
[fsl-defaults]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/FSL/defaults.h
[fsl-srt]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/FSL/fsl_srt.h
[fsl-d3d12-srt]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/FSL/d3d12_srt.h
[fsl-tool]: https://github.com/ConfettiFX/The-Forge/tree/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Tools/ForgeShadingLanguage
[fsl-compilers]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Tools/ForgeShadingLanguage/compilers.py#L32-L42
[fsl-vk-gen]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Tools/ForgeShadingLanguage/generators/vulkan.py#L31-L46
[vk-config]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Vulkan/VulkanConfig.h#L63
[vk-ext]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Vulkan/Vulkan.c#L326-L331
[vk-device-lost]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Vulkan/Vulkan.c#L764-L800
[vk-barrier]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Vulkan/Vulkan.c#L8404-L8573
[d3d12-split]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Direct3D12/Direct3D12.c#L5689-L5697
[d3d12-reset]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Direct3D12/Direct3D12.c#L6001-L6014
[mtl-barrier]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/Graphics/Metal/MetalRenderer.mm#L4543-L4561
[os-reset]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Common_3/OS/Interfaces/IOperatingSystem.h#L398
[ut01-frame]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Examples_3/Unit_Tests/src/01_Transformations/01_Transformations.cpp#L911-L1072
[vb2]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Examples_3/Visibility_Buffer2/src/Visibility_Buffer.cpp
[vb2-persistent]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Examples_3/Visibility_Buffer2/src/Shaders/FSL/PersistentSet.h
[vb2-perframe]: https://github.com/ConfettiFX/The-Forge/blob/cd5046893faba2dc7869243873bf01f02a6f0df9/Examples_3/Visibility_Buffer2/src/Shaders/FSL/PerFrameSet.h
