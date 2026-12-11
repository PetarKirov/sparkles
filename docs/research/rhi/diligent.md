# Diligent Engine core (C++, with a C interface)

A tracked cross-API RHI in the D3D11-to-D3D12 tradition: one object model over Direct3D 11,
Direct3D 12, OpenGL/GLES, Vulkan, WebGPU and (commercially) Metal, with automatic resource
state transitions that can be switched off per call, and the same headers compilable as C.

| Field                 | Value                                                                                                                                                                    |
| --------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| **Language**          | C++14-era C++ core; every public interface header also compiles as C (`DILIGENT_C_INTERFACE`)                                                                            |
| **License**           | Apache 2.0 ([`License.txt`][license]); the Metal backend is closed and licensed separately ([`GraphicsEngineMetal/readme.md`][metal-readme])                             |
| **Repository**        | [DiligentGraphics/DiligentCore][repo] (core); the umbrella is [DiligentGraphics/DiligentEngine][engine]                                                                  |
| **Documentation**     | [README "API Basics"][readme], [Doxygen docs][docs], [`doc/PerformanceGuide.md`][perf-guide], [2016 binding-model article][binding-blog]                                 |
| **Key authors**       | Egor Yusov and Diligent Graphics contributors                                                                                                                            |
| **Category**          | `tracked cross-API RHI` ([tiers](./concepts.md#abstraction-tiers))                                                                                                       |
| **Backends**          | D3D11, D3D12, OpenGL 4.x / GLES 3.x, Vulkan, WebGPU (Dawn / Emscripten); Metal for commercial clients only                                                               |
| **Hardware floor**    | Lowest common denominator of D3D11 / GL 4.2 / GLES 3.0-class hardware; modern features (bindless, mesh shaders, ray tracing, native fences) are queried `DeviceFeatures` |
| **Revision surveyed** | `18dc3f98d757d5e94a5978404d78d18a4ea410ce` (2026-12-09); release history ends at v2.5.6 plus "Current progress" entries up to API256021                                  |

---

## Overview

### What it solves

Diligent gives an application one API that runs both on the "big" explicit APIs (D3D12,
Vulkan, Metal) and on the immediate-mode ones (D3D11, GL, WebGPU), without making the
application write barriers or descriptor management for each. The core idea is a three-tier
classification of shader variables by update frequency, a per-pipeline or shared
[`IPipelineResourceSignature`][prs-h], a shader resource binding object (`IShaderResourceBinding`,
"SRB") that caches the descriptors, and a context (`IDeviceContext`) that tracks every
resource's state and inserts transitions on request.

### Design philosophy

The README positions the library as a portable low-level API rather than an engine:

> "Diligent Core is a modern, cross-platform low-level graphics API that forms the foundation of
> Diligent Engine." — [`README.md`][readme]

Resource binding is organised around expected change frequency, which the README states
directly:

> "To allow grouping of resources based on the expected frequency of resource bindings
> changes, Diligent Engine introduces classification of shader variables" — [`README.md`][readme]

and state management is automatic but escapable. The enum that controls it is documented as
not thread-safe by design:

> "As automatic state management is not thread-safe, no other thread is allowed to read or
> write the state of the resources being transitioned." — [`DeviceContext.h`][ctx-transition-mode]

The result is a tracked RHI in the same family as [NVRHI](./nvrhi.md) and [wgpu](./wgpu.md),
but with a D3D11-shaped surface (contexts, views, `Map`/`Unmap`, usage enums) and a large
amount of machinery to hide the explicit APIs underneath.

## How it works

Public API lives in [`Graphics/GraphicsEngine/interface/`][iface-dir] (36 `.h` headers plus
`GraphicsTypesX.hpp`); backend-specific extension interfaces (`IRenderDeviceVk`,
`ITextureD3D12`, …) live under each `GraphicsEngine<API>/interface/`. Every object is a
reference-counted COM-like interface deriving from `IObject` (`QueryInterface`, `AddRef`,
`Release`, [`Primitives/interface/Object.h`][object-h]). An application:

1. creates an engine factory per backend (`IEngineFactoryVk`, `IEngineFactoryD3D12`, …),
   which yields an `IRenderDevice`, one or more immediate `IDeviceContext`s, optional deferred
   contexts, and an `ISwapChain`;
2. creates shaders (`ShaderCreateInfo`, HLSL by default) and a PSO whose `ResourceLayout`
   classifies each variable as static, mutable or dynamic;
3. binds static variables on the PSO, creates an SRB for mutable/dynamic ones, and commits it;
4. records draws on the context with a `RESOURCE_STATE_TRANSITION_MODE` per call.

The README's draw path, verbatim ([`README.md`][readme]):

```cpp
m_pContext->SetRenderTargets(1, &pRTV, pDSV, RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
m_pContext->ClearRenderTarget(pRTV, ClearColor, RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
m_pContext->SetVertexBuffers(0, 1, buffer, offsets, SET_VERTEX_BUFFERS_FLAG_RESET,
                             RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
m_pContext->SetIndexBuffer(m_pIndexBuffer, 0, RESOURCE_STATE_TRANSITION_MODE_TRANSITION);
m_pContext->SetPipelineState(m_pPSO);
m_pContext->CommitShaderResources(m_pSRB, COMMIT_SHADER_RESOURCES_FLAG_TRANSITION_RESOURCES);
DrawIndexedAttribs attrs;
attrs.IndexType  = VT_UINT16;
attrs.NumIndices = 36;
attrs.Flags      = DRAW_FLAG_VERIFY_STATES;
pContext->DrawIndexed(attrs);
```

The same calls exist in C as macros over the vtable, exercised by an include test
([`DeviceContextH_test.c`][c-include-test]):

```c
IDeviceContext_SetPipelineState(pCtx, (struct IPipelineState*)NULL);
IDeviceContext_CommitShaderResources(pCtx, (struct IShaderResourceBinding*)NULL, RESOURCE_STATE_TRANSITION_MODE_NONE);
IDeviceContext_DrawIndexed(pCtx, (struct DrawIndexedAttribs*)NULL);
IDeviceContext_TransitionResourceStates(pCtx, 1u, (const struct StateTransitionDesc*)NULL);
```

---

## Resources and memory

- **Buffers and textures are objects, not pointers.** `IRenderDevice::CreateBuffer` /
  `CreateTexture` take a `BufferDesc`/`TextureDesc` with a D3D11-style `USAGE`
  (`IMMUTABLE`, `DEFAULT`, `DYNAMIC`, `STAGING`, `UNIFIED`, `SPARSE`; [`GraphicsTypes.h`][types-usage])
  and `BIND_*` flags. Each texture creates a default view per bind flag
  (`ITexture::GetDefaultView`). There is **no buffer-device-address query** in the public
  interface (no `DeviceAddress` member in `Buffer.h` or `GraphicsTypes.h` at the surveyed
  revision), so the [GPU-pointer model](./concepts.md#gpu-pointers-buffer-device-address) is
  out of reach without dropping to the native `IBufferVk`/`IBufferD3D12` handles.
- **The library suballocates.** The Vulkan backend has its own block allocator
  ([`VulkanUtilities/MemoryManager.cpp`][vk-memmgr]) rather than VMA; D3D12 uses committed
  resources plus internal ring/dynamic heaps.
- **Dynamic data goes through a per-context ring.** `USAGE_DYNAMIC` buffers are mapped with
  `MAP_FLAG_DISCARD` each frame and live in a dynamic heap (Vulkan:
  [`VulkanDynamicHeap.cpp`][vk-dynheap]) whose space is recycled by `FinishFrame()`. The
  Performance Guide notes the per-draw cost: dynamic buffers "introduce some overhead in every
  draw or dispatch command that uses an SRB with dynamic buffers" unless the draw passes
  `DRAW_FLAG_DYNAMIC_RESOURCE_BUFFERS_INTACT` ([`PerformanceGuide.md`][perf-guide]).
- **Unified memory** is first-class: `USAGE_UNIFIED` targets CPU-and-GPU-visible memory and
  `AdapterMemoryInfo::UnifiedMemory` / `UnifiedMemoryCPUAccess` report how much there is and
  how it may be accessed ([`GraphicsTypes.h`][types-usage]). That covers both UMA and
  ReBAR-style [upload paths](./concepts.md#upload-paths-rebar-uma-staging), but as a
  per-resource usage, not as a general `malloc`.
- **Placement and aliasing** exist only for sparse resources: `IDeviceMemory` +
  `USAGE_SPARSE`, and `STATE_TRANSITION_FLAG_ALIASING` is "currently it is only supported for
  sparse resources that were created with aliasing flag" ([`DeviceContext.h`][ctx-state-desc]).
- **Upload helpers** sit above the core in `GraphicsTools` (`GPUUploadManager`,
  `BufferSuballocator`, `DynamicTextureAtlas`, `VertexPool`;
  [`GraphicsTools/interface/`][gfxtools-dir]).

## Binding model

Diligent's [binding model](./concepts.md#binding-models) is its most distinctive feature:

| Variable type | Set on           | Set how often                 | Cost                                                                 |
| ------------- | ---------------- | ----------------------------- | -------------------------------------------------------------------- |
| `STATIC`      | PSO or signature | once                          | copied into each SRB at creation                                     |
| `MUTABLE`     | SRB              | once per SRB ("per material") | same storage as static                                               |
| `DYNAMIC`     | SRB              | any number of times           | "some overhead every time an SRB is committed" ([guide][perf-guide]) |

([`ShaderResourceVariable.h`][srv-h], [`PerformanceGuide.md`][perf-guide].)

- **Signatures.** `PipelineResourceSignatureDesc` lists resources, immutable samplers and a
  `BindingIndex`; a PSO may combine up to `MAX_RESOURCE_SIGNATURES` = 8 of them
  ([`PipelineResourceSignature.h`][prs-h], [`Constants.h`][constants-h]). This is the explicit
  equivalent of Vulkan descriptor-set layouts / D3D12 root-signature ranges; a PSO without
  explicit signatures gets an implicit one from shader reflection.
- **Name-based binding.** Variables are looked up by shader name
  (`m_pSRB->GetVariable(SHADER_TYPE_PIXEL, "tex2DDiffuse")->Set(...)`), or bulk-bound from an
  `IResourceMapping` name → resource table. The engine type-checks every bind at run time.
- **Inline constants** (push/root constants) were added recently:
  `PIPELINE_RESOURCE_FLAG_INLINE_CONSTANTS`, `IShaderResourceVariable::SetInlineConstants`
  (API256013, [`ReleaseHistory.md`][release-history]). See
  [root arguments](./concepts.md#root-arguments).
- **Bindless** is a capability bit plus run-time arrays, not a heap model:
  `DeviceFeatures::BindlessResources` and `ShaderResourceRuntimeArrays` ("always enabled in
  DirectX12 backend and can optionally be enabled in Vulkan backend. Run-time sized shader
  arrays are not available in other backends"), and `PIPELINE_RESOURCE_FLAG_RUNTIME_ARRAY` on a
  signature resource ([`GraphicsTypes.h`][types-features], [`PipelineResourceSignature.h`][prs-h]).
  A bindless texture table is therefore still a variable in an SRB, sized and bound through the
  same descriptor machinery, not a [global descriptor heap](./concepts.md#bindless-and-descriptor-heaps)
  indexed by 32-bit handles.

## Pipelines and shaders

- **PSO contents.** Graphics PSOs carry shaders, input layout, blend/rasterizer/depth state,
  render-target formats (or a render pass + subpass), and the resource layout/signatures —
  the full D3D12 PSO, with no [dynamic-state](./concepts.md#dynamic-state) extension beyond
  viewport/scissor/stencil-ref/blend-factors. Specialization constants arrived in API256014.
- **Shader languages.** `SHADER_SOURCE_LANGUAGE_HLSL`, `GLSL`, `GLSL_VERBATIM`, `MSL`,
  `MSL_VERBATIM`, `MTLB`, `WGSL`, `BYTECODE`; compilers `GLSLANG`, `DXC`, `FXC`
  ([`Shader.h`][shader-h]). HLSL is the portable path:

  | Target  | Path                                                                                                   |
  | ------- | ------------------------------------------------------------------------------------------------------ |
  | D3D11   | FXC                                                                                                    |
  | D3D12   | FXC or DXC                                                                                             |
  | Vulkan  | glslang's HLSL front end or DXC → SPIR-V; `SHADER_COMPILE_FLAG_HLSL_TO_SPIRV_VIA_GLSL` routes via GLSL |
  | GL/GLES | in-house `HLSL2GLSLConverter` (source-to-source) then the driver's GLSL compiler                       |
  | WebGPU  | HLSL → SPIR-V → WGSL with Tint (`ConvertSPIRVtoWGSL`, [`WGSLUtils.hpp`][wgsl-utils])                   |
  | Metal   | closed backend (SPIRV-Cross is vendored in `ThirdParty/`; not verified how the closed backend uses it) |

  The vendored toolchain is large: glslang, DXC, SPIRV-Cross, SPIRV-Tools, Dawn/Tint, xxHash
  ([`ThirdParty/`][thirdparty]). See [shader cross-compilation](./concepts.md#shader-cross-compilation).

- **Reflection** is in-house per target (`SPIRVShaderResources`, `WGSLShaderResources`,
  D3D reflection) and drives implicit signatures and name binding.
- **Caching and offline builds.** Three layers: `IPipelineStateCache` (native PSO caches);
  `IRenderStateCache` in `GraphicsTools`, which content-hashes shader sources and
  includes and reloads compiled objects ([`RenderStateCache.h`][rsc-h]); and the
  **Archiver** ([`Archiver.h`][archiver-h]), which serializes shaders/PSOs/signatures for any
  set of backends (D3D11, D3D12, GL, GLES, Vulkan, Metal macOS/iOS, WebGPU) into one archive
  that `IDearchiver` unpacks at run time without a compiler. Async shader/PSO compilation
  (`SHADER_COMPILE_FLAG_ASYNCHRONOUS`, `PSO_CREATE_FLAG_ASYNCHRONOUS`) landed in v2.5.6.

## Synchronization

Diligent is the clearest example in this tree of
[automatic state tracking](./concepts.md#automatic-state-tracking) with an opt-out:

- **One state per resource.** `ITexture::GetState`/`SetState` and the buffer equivalents
  store a single `RESOURCE_STATE` bitmask per resource ([`Texture.h`][texture-h]); there is no
  per-subresource tracking. Subresource transitions are possible only through
  `TransitionResourceStates` without `STATE_TRANSITION_FLAG_UPDATE_STATE`.
- **Every command that touches resources takes a mode**
  ([`DeviceContext.h`][ctx-transition-mode]):
  `RESOURCE_STATE_TRANSITION_MODE_NONE` (no transition, no validation),
  `_TRANSITION` (transition to what the command needs) and `_VERIFY` (debug-only check).
  `CommitShaderResources(..., TRANSITION_RESOURCES)` walks every resource in the SRB.
- **Manual barriers are resource lists.** `TransitionResourceStates(count, StateTransitionDesc*)`
  takes per-resource old/new states, an optional mip/slice range, `STATE_TRANSITION_TYPE`
  (`IMMEDIATE`, or `BEGIN`/`END` split barriers) and flags `UPDATE_STATE`,
  `DISCARD_CONTENT`, `ALIASING` ([`DeviceContext.h`][ctx-state-desc]). A UAV barrier is a
  transition from `UNORDERED_ACCESS` to itself. There is no
  [global barrier](./concepts.md#barriers-resource-lists-vs-global).
- **Multithreading forces manual mode.** The documented rule is that a resource used by
  several contexts must be put into `RESOURCE_STATE_UNKNOWN` to disable tracking, and the
  application then owns its transitions ([`TransitionResourceStates` docs][ctx-transitions]).
- **Queue-type caveat.** The header warns that the same abstract state maps to different
  native states by context type: "Using TransitionResourceStates() with NewState =
  RESOURCE_STATE_SHADER_RESOURCE will not invalidate cache in graphics shaders" when issued in
  a compute context ([`DeviceContext.h`][ctx-transitions]).
- **Image layouts** are derived from `RESOURCE_STATE` inside the Vulkan backend; the
  application never sees `VkImageLayout` ([image layouts](./concepts.md#image-layouts)).
- **Fences** are 64-bit (`IFence`, `EnqueueSignal`, `DeviceWaitForFence`); `NativeFence`
  reports whether they are real timeline objects or emulated
  ([`GraphicsTypes.h`][types-features]; [timeline semaphores](./concepts.md#timeline-semaphores)).
- **No render graph** in the core.

## Commands and submission

- **Contexts, not command buffers.** `IDeviceContext` is a stateful D3D11-style context.
  Immediate contexts map to hardware queues (`EngineCreateInfo::pImmediateContextInfo` /
  `NumImmediateContexts`, one per requested queue), so async compute and copy queues are
  separate immediate contexts with their own `RESOURCE_STATE` semantics.
- **Deferred contexts** record on worker threads: `Begin(immediateContextId)` → record →
  `FinishCommandList(&ICommandList)` → `ExecuteCommandLists` on the immediate context. They can
  be created up front (`NumDeferredContexts`) or later with `IRenderDevice::CreateDeferredContext`
  (API256007, [`RenderDevice.h`][device-h]); the header notes "Deferred contexts are not
  supported in OpenGL and WebGPU backends". Combined with the thread-safety rule above,
  parallel recording implies manual transitions for shared resources.
- **Render passes.** Both models exist: `SetRenderTargets` (an implicit pass; on Vulkan
  without dynamic rendering, backed by `FramebufferCache` / `RenderPassCache`,
  [`RenderDeviceVkImpl.cpp`][vk-device-impl]) and explicit `IRenderPass` / `IFramebuffer` with
  subpasses, which the Performance Guide recommends "for better performance on mobile GPUs"
  ([guide][perf-guide]; [render passes](./concepts.md#render-passes-and-tile-based-gpus)).
- **Indirect.** `DrawIndirect`, `DrawIndexedIndirect` with optional count buffer,
  `DrawMeshIndirect`, `DispatchComputeIndirect`; no indirect pipeline switching, no work graphs.

## Presentation and device lifecycle

- **Swapchain** objects per platform (`ISwapChain`, created by the factory with a
  `NativeWindow`); `Present` on the primary swap chain also calls `FinishFrame()`, which
  recycles dynamic memory. OpenXR swapchain helpers were added in API256001.
- **Headless** use is possible (create a device without a swap chain;
  `OffScreenSwapChain.hpp` in GraphicsTools).
- **Device loss is not part of the API.** There is no device-lost query, callback or
  recovery path in `IRenderDevice`/`IDeviceContext`. In the Vulkan backend a failed submit is
  a development-build check: `DEV_CHECK_ERR(err == VK_SUCCESS, "Failed to submit command buffer
to the command queue")` followed by `(void)err` ([`CommandQueueVkImpl.cpp`][vk-queue]); the
  WebGPU backend installs a device-lost callback that only logs
  ([`EngineFactoryWebGPU.cpp`][webgpu-lost]). See [device loss](./concepts.md#device-loss).

## Portability and hardware floor

- **Backends**: D3D11 and D3D12 (Windows/UWP), GL/GLES (Windows, Linux, Android, macOS legacy,
  Web), Vulkan (Windows, Linux, Android, macOS/iOS via MoltenVK), WebGPU (native via Dawn,
  web via Emscripten), Metal (commercial). The README build matrix covers Win32, UWP, Linux,
  Android, macOS, iOS, tvOS and Web ([`README.md`][readme]).
- **Floors.** The Vulkan instance starts at `VK_API_VERSION_1_0` and raises to whatever the
  loader reports ([`Instance.cpp`][vk-instance]); D3D12 accepts feature levels down to 10_0 at
  device creation ([`RenderDeviceD3D12Impl.cpp`][d3d12-device]); on Windows the GL context
  asks for 4.4, 4.3, then 4.2 ([`GLContextWindows.cpp`][gl-context]).
- **Capability model.** `DeviceFeatures` is a long list of `DEVICE_FEATURE_STATE`
  (`DISABLED`/`ENABLED`/`OPTIONAL`) that the application requests at creation and reads back
  ([`GraphicsTypes.h`][types-features]).
- **Tilers.** Native Vulkan subpasses are exposed; the guide says Metal and "Vulkan on top of
  Metal don't natively support subpasses" and points to tile shaders/imageblocks
  ([guide][perf-guide]); `TileShaders` is a device feature.
- **Software rasterizers.** `ADAPTER_TYPE_SOFTWARE` is reported for
  `VK_PHYSICAL_DEVICE_TYPE_CPU` (lavapipe, SwiftShader) and for WARP on D3D12
  ([`VulkanTypeConversions.cpp`][vk-conv]).

## Tooling and validation

- **Own validation layer in debug/development builds**: every bind, transition (`VERIFY`
  mode), draw (`DRAW_FLAG_VERIFY_STATES`) and render-target format check (now a
  format-hash comparison, API256003) is checked on the CPU, independently of the native
  validation layers.
- **Native interop** is broad: devices can be attached to existing D3D11/D3D12/GL/Vulkan
  objects and every object exposes its native handle ([README "Low-level API
  interoperability"][readme]), which keeps RenderDoc/PIX/Nsight captures readable.
- **C interface test coverage**: a C include test per header
  ([`Tests/IncludeTest`][c-include-test]) and C-language API tests
  ([`Buffer_C_Test.c`][c-api-test]).

## Overhead

- **No published per-draw numbers** in the repository; the Performance Guide is qualitative.
- **Known costs**: dynamic variables cost on every `CommitShaderResources`; dynamic buffers
  cost on every draw unless flagged intact; automatic transitions cost a per-resource state
  check per command; every object is atomically reference-counted (`IObject`).
- **Mitigations** are flags the application must remember: `DRAW_FLAG_DYNAMIC_RESOURCE_BUFFERS_INTACT`,
  `DRAW_FLAG_INLINE_CONSTANTS_INTACT`, `PIPELINE_RESOURCE_FLAG_NO_DYNAMIC_BUFFERS`,
  `SRBAllocationGranularity`, and `RESOURCE_STATE_TRANSITION_MODE_NONE` with manual
  transitions.

## API surface and ergonomics

- **Size.** `wc -l Graphics/GraphicsEngine/interface/*.h` = 19,824 lines across 36 headers
  (`DeviceContext.h` alone 3,919, `GraphicsTypes.h` 4,943), plus 1,330 lines in
  `Primitives/interface/*.h`. This is the core interface only; GraphicsTools, Archiver and the
  per-backend interfaces add more.
- **Handle model.** Reference-counted interfaces (`RefCntAutoPtr<T>` in C++, manual
  `AddRef`/`Release` in C). Descriptions are plain structs with default initializers in C++.
- **C ABI by construction.** The same headers expand to C when `DILIGENT_C_INTERFACE` is 1
  (the default when not compiling as C++; [`CommonDefinitions.h`][common-defs]). Each
  interface becomes `typedef struct IFoo { struct IFooVtbl* pVtbl; } IFoo;`, methods become
  function pointers in the vtable, and calls are macros: `CALL_IFACE_METHOD(Iface, Method,
This, ...)` expands to `(This)->pVtbl->Iface.Method((IIface*)(This), ...)`
  ([`CommonDefinitions.h`][common-defs], [`DefineInterfaceHelperMacros.h`][iface-macros]).
  On MSVC the calling convention is pinned to `__cdecl` (`DILIGENT_CALL_TYPE`).
- **Binding from D.** Feasible and mechanical: the vtable layout is COM-like single
  inheritance, so D can either mirror the C structs-of-function-pointers or declare
  `extern(C++) interface`s with matching method order. Enums are typed
  (`DILIGENT_TYPED_ENUM(X, Uint8)`), so D enums need explicit base types. Default member
  values exist only on the C++ side (`DEFAULT_INITIALIZER` expands to nothing in C), so a D
  binding must reproduce the defaults by hand. No D binding was found
  (web search, 2026-12-11).

## Strengths

- **Mature breadth**: six backends including D3D11, GL/GLES and WebGPU, with one API and an
  offline archive format spanning all of them.
- **Gradual explicitness**: automatic transitions for beginners, `VERIFY` for checking, `NONE` +
  `TransitionResourceStates` (with split barriers and subresource ranges) for experts, chosen
  per call.
- **Frequency-classified binding** maps well onto descriptor sets and root tables and lets
  static/mutable data be written once.
- **Real C ABI** generated from the same headers, tested in CI; directly bindable from D.
- **Strong offline story**: render state cache, archiver/dearchiver, async compilation, PSO
  caches.
- **Wide interop**: attach to existing native devices; native handles everywhere.

## Weaknesses

- **D3D11-era surface on top of D3D12-era backends**: name-based variable lookup, views,
  `USAGE_DYNAMIC` rings and per-commit SRB walks are the machinery
  [No Graphics API](./no-graphics-api/index.md) argues is unnecessary on bindless hardware.
- **No GPU pointers** (no buffer device address in the public API) and bindless only as
  run-time arrays inside an SRB.
- **Whole-resource state tracking** that is explicitly not thread-safe; parallel recording
  pushes the application back to manual transitions.
- **No device-loss API**; Vulkan submit errors are checked only in development builds.
- **Heavy dependency footprint** (glslang, DXC, SPIRV-Cross, SPIRV-Tools, Dawn/Tint) and a
  large interface (~20k header lines).
- **Metal is closed-source**, so the Apple path for an open-source user is MoltenVK.

## Key design decisions and trade-offs

| Decision                                                         | Rationale                                                            | Trade-off                                                                                  |
| ---------------------------------------------------------------- | -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| Static / mutable / dynamic variable classes                      | Group bindings by update frequency; map to sets/tables efficiently   | Name-based binding and per-commit walks for dynamic variables cost CPU                     |
| Per-call `RESOURCE_STATE_TRANSITION_MODE`                        | Let the same API serve automatic and manual state management         | Automatic mode is single-threaded per resource; two mental models in one codebase          |
| Single tracked state per resource                                | Cheap bookkeeping; matches common usage                              | Subresource transitions need manual barriers that bypass tracking                          |
| HLSL as the portable source language, cross-compiled per backend | One shader language for D3D-heavy teams                              | Vendors glslang, DXC, Tint, SPIRV-Cross; GL path relies on an in-house HLSL→GLSL converter |
| Same headers compile as C via macros                             | Language bindings (.NET, C) without a separate wrapper layer         | Defaults vanish in C; macro-heavy headers are hard to read                                 |
| Keep D3D11 and GL backends                                       | Reach old and web hardware                                           | Lowest-common-denominator API shape (views, usage enums, implicit passes)                  |
| Archiver for all backends                                        | Ship precompiled bytecode for every target without runtime compilers | Build-time dependency on every compiler; archive versioning                                |

## Relevance to sparkles

- **Borrow the per-call verification idea, not the tracker.** A `VERIFY`-style mode (check
  declared states in debug builds, do nothing in release) suits a D RHI whose release path is
  explicit; sparkles' `checked` build type is a natural home for it.
- **Borrow the C-ABI discipline**: one header set with a stable vtable/struct layout is what
  makes Diligent bindable; a D RHI that wants C callers should design for `extern(C)` from the
  start instead of wrapping later.
- **Avoid name-based binding and `USAGE_DYNAMIC` rings** on the hot path; sparkles already
  generates SPIR-V from D shaders, so bindings can be resolved at compile time from the D
  shader types (`libs/shaders`).
- **Avoid making device loss a development-only assert**; `libs/vulkan` should surface
  `VK_ERROR_DEVICE_LOST` as an error value.
- **The archiver is the interesting part for CI**: precompiled per-target bytecode with a
  content hash is close to what `shader-compile` + the build graph already do.

## Sources

- [DiligentCore repository][repo] · [DiligentEngine umbrella][engine] · [Doxygen docs][docs]
- [`README.md` — API basics, binding model, draw path, interop][readme]
- [`ReleaseHistory.md` — API change log (inline constants, deferred contexts, specialization constants)][release-history]
- [`doc/PerformanceGuide.md`][perf-guide]
- [`Graphics/GraphicsEngine/interface/DeviceContext.h` — transition modes, `StateTransitionDesc`, `TransitionResourceStates`][ctx-transition-mode]
- [`Graphics/GraphicsEngine/interface/PipelineResourceSignature.h`][prs-h] · [`ShaderResourceVariable.h`][srv-h] · [`Shader.h`][shader-h] · [`GraphicsTypes.h`][types-usage] · [`Texture.h`][texture-h] · [`RenderDevice.h`][device-h] · [`Constants.h`][constants-h]
- [`Primitives/interface/CommonDefinitions.h`][common-defs] · [`DefineInterfaceHelperMacros.h`][iface-macros] · [`Object.h`][object-h]
- [`Tests/IncludeTest/GraphicsEngine/DeviceContextH_test.c`][c-include-test] · [`Tests/DiligentCoreAPITest/src/c_interface/Buffer_C_Test.c`][c-api-test]
- [Vulkan backend: `CommandQueueVkImpl.cpp`][vk-queue] · [`RenderDeviceVkImpl.cpp`][vk-device-impl] · [`MemoryManager.cpp`][vk-memmgr] · [`VulkanDynamicHeap.cpp`][vk-dynheap] · [`Instance.cpp`][vk-instance] · [`VulkanTypeConversions.cpp`][vk-conv]
- [WebGPU backend: `EngineFactoryWebGPU.cpp`][webgpu-lost] · [`ShaderTools/include/WGSLUtils.hpp`][wgsl-utils]
- [`GraphicsTools/interface/RenderStateCache.h`][rsc-h] · [`Archiver/interface/Archiver.h`][archiver-h] · [`GraphicsEngineMetal/readme.md`][metal-readme]
- [Resource binding model in Diligent Engine 2.0 (2016)][binding-blog]
- Related: [NVRHI](./nvrhi.md) · [wgpu](./wgpu.md) · [LLGL](./llgl.md) · [The Forge](./the-forge.md) · [Comparison](./comparison.md) · [Vulkan wrappers tree](../vulkan/index.md)

<!-- References -->

[repo]: https://github.com/DiligentGraphics/DiligentCore/tree/18dc3f98d757d5e94a5978404d78d18a4ea410ce
[engine]: https://github.com/DiligentGraphics/DiligentEngine/tree/46f44a362cd69c66b8745520e2b4ff8df3c5625c
[docs]: https://diligentgraphics.github.io/docs
[binding-blog]: http://diligentgraphics.com/2016/03/23/resource-binding-model-in-diligent-engine-2-0/
[license]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/License.txt
[readme]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/README.md
[release-history]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/ReleaseHistory.md
[perf-guide]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/doc/PerformanceGuide.md
[iface-dir]: https://github.com/DiligentGraphics/DiligentCore/tree/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface
[ctx-transition-mode]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/DeviceContext.h#L245-L273
[ctx-state-desc]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/DeviceContext.h#L2276-L2356
[ctx-transitions]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/DeviceContext.h#L3515-L3545
[prs-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/PipelineResourceSignature.h#L93-L159
[srv-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/ShaderResourceVariable.h#L45-L67
[shader-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/Shader.h#L48-L121
[types-usage]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/GraphicsTypes.h#L186-L226
[types-features]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/GraphicsTypes.h#L1680-L1800
[texture-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/Texture.h#L510-L524
[device-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/RenderDevice.h#L344-L351
[constants-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngine/interface/Constants.h#L48
[common-defs]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Primitives/interface/CommonDefinitions.h#L35-L95
[iface-macros]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Primitives/interface/DefineInterfaceHelperMacros.h#L49-L90
[object-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Primitives/interface/Object.h
[c-include-test]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Tests/IncludeTest/GraphicsEngine/DeviceContextH_test.c
[c-api-test]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Tests/DiligentCoreAPITest/src/c_interface/Buffer_C_Test.c
[vk-queue]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineVulkan/src/CommandQueueVkImpl.cpp#L189-L191
[vk-device-impl]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineVulkan/src/RenderDeviceVkImpl.cpp#L153-L157
[vk-memmgr]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineVulkan/src/VulkanUtilities/MemoryManager.cpp
[vk-dynheap]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineVulkan/src/VulkanDynamicHeap.cpp
[vk-instance]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineVulkan/src/VulkanUtilities/Instance.cpp#L274
[vk-conv]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineVulkan/src/VulkanTypeConversions.cpp#L1859
[d3d12-device]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineD3D12/src/RenderDeviceD3D12Impl.cpp#L73-L78
[gl-context]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineOpenGL/src/GLContextWindows.cpp#L149
[webgpu-lost]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineWebGPU/src/EngineFactoryWebGPU.cpp#L201-L212
[wgsl-utils]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/ShaderTools/include/WGSLUtils.hpp#L48
[thirdparty]: https://github.com/DiligentGraphics/DiligentCore/tree/18dc3f98d757d5e94a5978404d78d18a4ea410ce/ThirdParty
[gfxtools-dir]: https://github.com/DiligentGraphics/DiligentCore/tree/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsTools/interface
[rsc-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsTools/interface/RenderStateCache.h
[archiver-h]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/Archiver/interface/Archiver.h
[metal-readme]: https://github.com/DiligentGraphics/DiligentCore/blob/18dc3f98d757d5e94a5978404d78d18a4ea410ce/Graphics/GraphicsEngineMetal/readme.md
