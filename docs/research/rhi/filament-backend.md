# Filament backend (C++)

The `filament::backend` layer of Google's Filament renderer: a mobile-first engine RHI that serializes every GPU call into a command stream consumed by a dedicated driver thread, with OpenGL ES 3.0 as its default floor and Vulkan, Metal and WebGPU drivers behind one macro-generated `Driver` interface.

| Field             | Value                                                                                                                                          |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C++17 (backend headers), Objective-C++ (Metal driver)                                                                                          |
| License           | Apache-2.0 ([`LICENSE`][license])                                                                                                              |
| Repository        | [google/filament][repo] — backend under [`filament/backend/`][backend-dir]                                                                     |
| Documentation     | [Filament docs site][docs-site] · [Materials guide][materials-doc] · in-tree notes ([`framegraph.md`][fg-note], [`AI_CONTEXT.md`][ai-context]) |
| Key authors       | Google Android graphics team (Mathias Agopian, Romain Guy and contributors)                                                                    |
| Category          | `engine RHI` (see [tiers][tiers])                                                                                                              |
| Backends          | OpenGL / OpenGL ES / WebGL 2, Vulkan, Metal, WebGPU (Dawn), plus a `NOOP` driver ([`Backend` enum][driverenums-backend])                       |
| Hardware floor    | OpenGL ES 3.0 by default (`FEATURE_LEVEL_1`); limited OpenGL ES 2.0 at `FEATURE_LEVEL_0`; Vulkan 1.1 required by the driver; any Metal device  |
| Revision surveyed | [`4e2df5e24d745a332faacccd5dd10660f232e514`][repo-sha] (2026-10-26, between tags `v1.79` and `v1.80.0`)                                        |

> [!NOTE]
> Filament is an engine, not a standalone graphics library: `filament::backend` is
> consumed by the engine's renderer and `FrameGraph`, and most of its headers live in
> `include/private/backend/`, which the tree itself says
> _"are only public to filament and cannot be used by end-users"_
> ([`include/private/backend/README.md`][private-readme]). This deep-dive studies it as an
> RHI design; see [concepts][concepts-rhi] for the shared vocabulary.

---

## Overview

### What it solves

Filament has to render physically-based scenes on the long tail of Android devices — Adreno, Mali and PowerVR GPUs behind OpenGL ES drivers of very uneven quality — while also shipping on iOS/macOS (Metal), desktop (Vulkan/GL) and the web (WebGL 2, WebGPU). Its backend therefore solves three problems at once:

1. **One API over four very different drivers.** The engine speaks a single vocabulary (`createTexture`, `beginRenderPass`, `bindPipeline`, `bindDescriptorSet`, `draw2`) and each driver translates it, including emulating Vulkan-style descriptor sets on OpenGL.
2. **Keep the engine thread free of driver cost.** All non-query calls are recorded into a ring buffer and executed later on a separate driver ("backend") thread — the GL-era answer to driver CPU overhead, still used on every backend.
3. **Survive mobile drivers.** The OpenGL driver carries a `Bugs` table of 20 driver workarounds ([`OpenGLContext.h` L221–L309][glcontext-bugs]), and render passes are designed around tile-based GPUs' load/store semantics.

### Design philosophy

From the repository README ([`README.md`][readme]):

> _"Filament is a real-time physically based rendering engine for Android, iOS, Linux, macOS, Windows, and WASM. It is designed to be as small as possible and as efficient as possible on Android."_

And on threading, from the in-tree architecture notes ([`AI_CONTEXT.md` L17][ai-context]):

> _"It has a strict thread separation model: a main thread where the user modifies scene state, and a render command queue thread that communicates with GPU APIs."_

The backend's shape follows from those two sentences: a small, closed, engine-private command vocabulary (no extensibility for third parties), deferred execution on a driver thread, and a lowest-common-denominator model chosen so that the OpenGL ES driver — not Vulkan — is the reference implementation the others must match. The only feature axis exposed to content is a four-step `FeatureLevel` ladder named after OpenGL ES versions ([`DriverEnums.h` L155–L160][driverenums-fl]).

---

## How it works

### File layout

| Path                                                                   | Role                                                                                                             |
| ---------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------- |
| [`include/private/backend/DriverAPI.inc`][driverapi]                   | The whole command vocabulary, as `DECL_DRIVER_API*` X-macros (150 entries, 50 of them synchronous)               |
| [`include/private/backend/Driver.h`][driver-h]                         | Abstract `Driver`: expands `DriverAPI.inc` into virtuals; the `S`/`R` split for handle-returning calls           |
| [`include/private/backend/CommandStream.h`][cmdstream]                 | Expands `DriverAPI.inc` again into inline recorders that placement-new a `Command` into a `CircularBuffer`       |
| [`include/private/backend/HandleAllocator.h`][handlealloc]             | Three-bucket pool allocator for `Handle<HwX>` objects, sized per backend                                         |
| [`include/backend/DriverEnums.h`][driverenums] (1,891 lines)           | Every enum and POD the API passes: limits, `FeatureLevel`, `DescriptorSetLayout`, `RenderPassParams`, …          |
| [`include/backend/PipelineState.h`][pipelinestate]                     | The 52-byte `PipelineState` POD bound per draw                                                                   |
| `src/opengl/`, `src/vulkan/`, `src/metal/`, `src/webgpu/`, `src/noop/` | The drivers (e.g. [`VulkanDriver.cpp`][vkdriver], [`OpenGLDriver.cpp`][gldriver], [`MetalDriver.mm`][mtldriver]) |
| [`libs/filamat/src/GLSLPostProcessor.cpp`][glslpp]                     | Offline shader pipeline used by `matc`: GLSL → glslang → SPIR-V → SPIRV-Cross / Tint                             |

### One vocabulary, three expansions

`DriverAPI.inc` has no include guard; its header comment explains the trick ([`DriverAPI.inc` L19–L39][driverapi-howto]):

> _"The DECL_DRIVER_API() macro must be defined before including this file … The following example adds all the driver methods as virtual members of class"_

The same list is expanded three times: as pure virtuals in `Driver`, as recorders in `CommandStream`, and as a `Dispatcher` table of execute thunks. `CommandStream`'s expansion is the core of the design ([`CommandStream.h` L212–L241][cmdstream-macros]):

```cpp
// filament/backend/include/private/backend/CommandStream.h
#define DECL_DRIVER_API(methodName, paramsDecl, params)                                         \
    inline void methodName(paramsDecl) noexcept {                                               \
        DEBUG_COMMAND_BEGIN(methodName, false, params);                                         \
        using Cmd = COMMAND_TYPE(methodName);                                                   \
        void* const p = allocateCommand(sizeof(Cmd));                                           \
        new(p) Cmd(mDispatcher.methodName##_, APPLY(std::move, params));                        \
        DEBUG_COMMAND_END(methodName, false);                                                   \
    }

#define DECL_DRIVER_API_RETURN(RetType, methodName, paramsDecl, params)                         \
    inline RetType methodName(paramsDecl) noexcept {                                            \
        DEBUG_COMMAND_BEGIN(methodName, false, params);                                         \
        RetType result = mDriver.methodName##S();                                               \
        using Cmd = COMMAND_TYPE(methodName##R);                                                \
        void* const p = allocateCommand(sizeof(Cmd));                                           \
        new(p) Cmd(mDispatcher.methodName##_, RetType(result), APPLY(std::move, params));       \
        DEBUG_COMMAND_END(methodName, false);                                                   \
        return result;                                                                          \
    }
```

Three call kinds follow:

- **Asynchronous** (`DECL_DRIVER_API_N`): arguments are moved into a `std::tuple` inside a command record and the call returns immediately.
- **Handle-returning** (`DECL_DRIVER_API_RETURN` / `_TAGGED_R_N`): `createXS()` runs _synchronously on the caller's thread_ and only allocates a handle from the `HandleAllocator`; `createXR(handle, args…)` is recorded and later constructs the real GPU object on the driver thread. `Driver.h` declares exactly that pair ([`Driver.h` L137–L139][driver-sr]). The engine therefore gets a usable handle with no round-trip — the same "client-side ID reservation" trick as GL's `glGen*`.
- **Synchronous** (`DECL_DRIVER_API_SYNCHRONOUS`): capability queries (`isTextureFormatSupported`, `getFeatureLevel`, `isFrameBufferFetchSupported`, fence waits) call the driver directly from the engine thread.

### Hello triangle

The backend test suite drives `DriverApi` directly; this is the whole render loop of a triangle test ([`test_MissingRequiredAttributes.cpp` L64–L107][test-triangle]):

```cpp
// filament/backend/test/test_MissingRequiredAttributes.cpp (abridged)
DriverApi& api = getDriverApi();
auto swapChain = addCleanup(createSwapChain());
auto defaultRenderTarget = addCleanup(api.createDefaultRenderTarget());
TrianglePrimitive triangle(api);

PipelineState state = getColorWritePipelineState();
shader.addProgramToPipelineState(state);
RenderPassParams params = getClearColorDepthRenderPass();
params.viewport = getFullViewport();

api.makeCurrent(swapChain, swapChain);
api.beginFrame(0, 0, 0);
api.beginRenderPass(defaultRenderTarget, params);
state.primitiveType = PrimitiveType::TRIANGLES;
state.vertexBufferInfo = triangle.getVertexBufferInfo();
api.bindPipeline(state);
api.bindRenderPrimitive(triangle.getRenderPrimitive());
api.draw2(0, 3, 1);
api.endRenderPass();
api.flush();
api.commit(swapChain);
api.endFrame(0);
```

Note what is absent: no command-buffer object, no queue, no barrier, no image layout, no pipeline object creation. A "pipeline" is a POD passed by value at bind time.

---

## Resources and memory

**Handles, not pointers.** Every object is a 32-bit `Handle<HwX>` ([`Handle.h`][handle-h]) — `BufferObjectHandle`, `TextureHandle`, `RenderPrimitiveHandle`, `DescriptorSetHandle`, … The handle's storage comes from a `HandleAllocator<P0, P1, P2>`: three fixed-size pools chosen at compile time by the size of the backend's concrete type, with per-backend bucket sizes ([`HandleAllocator.h` L47–L52][handlealloc-sizes]):

```cpp
#define HandleAllocatorGL   HandleAllocator<32,  96, 184>    // ~4520 / pool / MiB
#define HandleAllocatorVK   HandleAllocator<64, 160, 312>    // ~1820 / pool / MiB
#define HandleAllocatorMTL  HandleAllocator<32,  64, 552>    // ~1660 / pool / MiB
// TODO WebGPU examine right size of handles
#define HandleAllocatorWGPU HandleAllocator<64, 160, 552>    // ~1820 / pool / MiB
```

Handles carry a 4-bit _age_ for use-after-free detection and an optional debug tag (every `create*` takes an `ImmutableCString tag`); a double free is a fatal check. The arena is mutex-guarded because `createXS()` runs on the engine thread while `destroy`/`handle_cast` run on the driver thread.

**Buffers.** Typed creation calls (`createVertexBuffer`, `createIndexBuffer`, `createBufferObject` with a `BufferObjectBinding` of vertex/uniform/SSBO) take a `BufferUsage` of `STATIC`/`DYNAMIC`, plus `SHARED_WRITE_BIT` for mappable buffers ([`DriverEnums.h` L587–L601][driverenums-usage]). Uploads go through `updateBufferObject(boh, BufferDescriptor&&, offset)`: a `BufferDescriptor` is a CPU pointer plus a release callback, so the engine hands ownership of the bytes to the driver thread and is called back once they are consumed. `updateBufferObjectUnsynchronized`, `*Async` variants with a `CallbackHandler`, and `mapBuffer` / `copyToMemoryMappedBuffer` (a `MemoryMappedBufferHandle` with `MapBufferAccessFlags::WRITE_BIT | INVALIDATE_RANGE_BIT`) are later additions for streaming.

**Who suballocates.** Each driver. The Vulkan driver uses VMA (`VmaAllocator` in [`VulkanBufferCache.h`][vk-buffercache]) and a `VulkanStagePool` of host-mappable staging buffers and images that _"periodically releas[es] stages that have been unused for a while"_ ([`VulkanStagePool.h` L209–L211][vk-stagepool]). There is no heap/placement API, no aliasing API, no GPU address exposed; transient aliasing happens one layer up, in the engine's `FrameGraph`, which reuses `Texture` handles across passes ([`framegraph.md`][fg-note]).

**Textures.** `createTexture` takes sampler type, levels, format, samples, size and a `TextureUsage` mask; views come from `createTextureView`/`createTextureViewSwizzle`; external images (Android `AHardwareBuffer`, `CVPixelBuffer`) have their own creation calls. On Vulkan, a texture that is only a transient attachment is created with `VK_MEMORY_PROPERTY_LAZILY_ALLOCATED_BIT` when the device offers it ([`VulkanTexture.cpp` L178][vk-texture-lazy], [L495][vk-texture-lazy2]) — tile memory, never backed by DRAM. Upload path: always staging through the driver; no ReBAR/UMA direct-write path is exposed (see [upload paths][concept-upload]).

## Binding model

Filament moved from GL-style numbered sampler/UBO slots to **Vulkan-style descriptor sets** in `v1.55.0` (release notes: _"Add descriptor sets to describe shader resources. [⚠️ **New Material Version**]"_, [`RELEASE_NOTES.md` L436][relnotes-ds]; tag published 2024-10-21, [release page][release-1550]). The API is now ([`DriverAPI.inc` L358–L363][driverapi-ds], [L548–L597][driverapi-bind]):

```cpp
DECL_DRIVER_API_TAGGED_R_N(backend::DescriptorSetLayoutHandle, createDescriptorSetLayout,
        backend::DescriptorSetLayout&&, info)
DECL_DRIVER_API_TAGGED_R_N(backend::DescriptorSetHandle, createDescriptorSet,
        backend::DescriptorSetLayoutHandle, dslh)
DECL_DRIVER_API_N(updateDescriptorSetBuffer,  /* dsh, binding, boh, offset, size */)
DECL_DRIVER_API_N(updateDescriptorSetTexture, /* dsh, binding, th, SamplerParams */)
DECL_DRIVER_API_N(bindDescriptorSet,
        backend::DescriptorSetHandle, dsh,
        backend::descriptor_set_t, set,
        backend::DescriptorSetOffsetArray&&, offsets)
```

- A `DescriptorSetLayout` is a label plus a `FixedCapacityVector<DescriptorSetLayoutDescriptor>`, each `{type, stageFlags, binding, flags, count}` ([`DriverEnums.h` L511–L545][driverenums-dsl], [L1455–L1458][driverenums-dslayout]). `DescriptorType` enumerates combined image-samplers by dimension × component type (`SAMPLER_2D_FLOAT`, `SAMPLER_CUBE_ARRAY_DEPTH`, …), `SAMPLER_EXTERNAL`, `UNIFORM_BUFFER`, `SHADER_STORAGE_BUFFER` and `INPUT_ATTACHMENT`; `DescriptorFlags::DYNAMIC_OFFSET` marks UBOs rebound per draw with an offset array.
- Limits are fixed constants: `MAX_DESCRIPTOR_SET_COUNT = 4` (_"guaranteed by Vulkan"_), `MAX_DESCRIPTOR_COUNT = 64` per set, `MAX_SAMPLER_COUNT = 62`, `MAX_SSBO_COUNT = 4`, and `MAX_PUSH_CONSTANT_COUNT = 32` 4-byte push constants ([`DriverEnums.h` L113–L146][driverenums-limits]).
- The engine uses three sets with fixed meaning — `PER_VIEW = 0`, `PER_RENDERABLE = 1`, `PER_MATERIAL = 2` ([`EngineEnums.h` L39–L43][engineenums]) — the classic frequency split.
- Per-draw scalars go through `setPushConstant(stage, index, PushConstantVariant)`; fragment-stage push constants arrived in `v1.72.0` ([`RELEASE_NOTES.md` L158][relnotes-pc]).

**Per backend.** Vulkan maps these 1:1 onto `VkDescriptorSetLayout`/`VkDescriptorSet` with caches ([`VulkanDescriptorSetCache.h`][vk-dscache]). Metal encodes each set as an **argument buffer** bound to a `[[buffer(n)]]` slot (`MetalDescriptorSet`, [`MetalHandles.h` L536][mtl-handles]; the shader side is rewritten by `matc`, [`GLSLPostProcessor.cpp` L451–L469][glslpp-argbuf]). WebGPU maps them to bind groups. OpenGL **emulates** them: `GLDescriptorSet` stores buffers/samplers and "conceptually bind[s] the set to the command buffer", resolved at draw time through a per-program `BindingMap` into GL binding points, with separate ES 2.0 records for UBO-less devices ([`GLDescriptorSet.h`][gl-ds]).

**Bindless: not applicable.** There is no descriptor indexing, no heap, no GPU address of a buffer. `FEATURE_LEVEL_CAPS` caps a stage at 16 samplers (31 at `FEATURE_LEVEL_3`, _"guaranteed by Metal"_) — a deliberate choice for the GLES floor ([`DriverEnums.h` L128–L138][driverenums-limits]). See [bindless][concept-bindless] and [binding models][concept-binding].

## Pipelines and shaders

**No pipeline objects in the API.** `PipelineState` is a 52-byte POD bound by value ([`PipelineState.h` L37–L47][pipelinestate-struct]):

```cpp
struct PipelineState {
    Handle<HwProgram> program;                                              //  4
    Handle<HwVertexBufferInfo> vertexBufferInfo;                            //  4
    PipelineLayout pipelineLayout;                                          // 16
    RasterState rasterState;                                                //  4
    StencilState stencilState;                                              // 12
    PolygonOffset polygonOffset;                                            //  8
    PrimitiveType primitiveType = PrimitiveType::TRIANGLES;                 //  1
    uint8_t padding[3] = {};                                                //  3
};
```

Each driver turns it into native state lazily. The Vulkan driver hashes a 320-byte `PipelineKey` (shader modules, render pass, topology, subpass index, vertex attributes/bindings, raster and stencil state, layout) with MurmurHash into a pipeline map backed by a `VkPipelineCache` ([`VulkanPipelineCache.h` L189–L219][vk-pipelinekey]); it uses `VK_KHR_dynamic_rendering` and `VK_EXT_vertex_input_dynamic_state` when present to shrink the key. This is the GL-style "PSO from current state" model: compatible with an immediate-mode engine, at the price of a hash per bind and a potential compile hitch at first draw (see [PSO explosion][concept-pso]).

**Fighting the hitch.** Filament's answers are layered:

1. **Offline variants.** A material is compiled by `matc` into a package holding every shader variant it may need (a 6-bit `Variant`, at most 64 per material: [`Variant.h`][variant-h]); there is no runtime shader generation from engine state, so the set of programs is closed and known at load time.
2. **Parallel program compilation.** `compilePrograms(CompilerPriorityQueue, …)` and the GL `ShaderCompilerService` compile/link programs off the critical path with priorities.
3. **Vulkan pipeline prewarm.** When `shouldUsePipelineCachePrewarming()` is on, `createProgram` queues an `asyncPrewarmCache` job that builds a representative pipeline on a compiler thread pool and immediately destroys it — _"We don't actually need this pipeline, we just wanted to force the driver to cache the pipeline's information."_ ([`VulkanPipelineCache.cpp` L292–L322][vk-prewarm]).
4. **App-provided blob cache.** `Platform::setBlobFunc(insertBlob, retrieveBlob)` lets the application persist driver program binaries (GL program binaries via `OpenGLBlobCache`) — Android's `EGL_ANDROID_blob_cache` model ([`Platform.h` L515–L552][platform-blob]).

**Shader cross-compilation.** Materials are written in a GLSL dialect inside `.mat` files. `matc` → `filamat`'s `GLSLPostProcessor` runs glslang to SPIR-V, optimizes with `spirv-opt`, and then emits: SPIR-V for Vulkan; ESSL 1.0/3.0 or desktop GLSL via SPIRV-Cross `CompilerGLSL` (when optimizing) for OpenGL; MSL via SPIRV-Cross `CompilerMSL` (optionally precompiled to a Metal library) for Metal; WGSL via Tint (`::tint::spirv::reader::ReadIR` → `WgslFromIR`) for WebGPU ([`GLSLPostProcessor.cpp` L413–L427][glslpp-msl], [L591–L660][glslpp-wgsl]). `ShaderLanguage` names the six outputs (`ESSL1`, `ESSL3`, `SPIRV`, `MSL`, `METAL_LIBRARY`, `WGSL`, [`DriverEnums.h` L217–L225][driverenums-lang]). `matc -a` accepts `opengl|vulkan|metal|webgpu|all` ([`CommandlineConfig.cpp` L331–L341][matc-cli]), although the [Materials guide][materials-doc] still documents only `opengl`/`vulkan`. Reflection is not done at runtime: binding layouts are emitted by `matc` into the package. See [shader cross-compilation][concept-xc], [SPIRV-Cross][spirv-cross] and [Tint][tint].

Compute exists (`dispatchCompute(ProgramHandle, uint3)`) but takes a program, not a pipeline; there is no ray tracing, mesh shading or tessellation.

## Synchronization

**Fully implicit in the API.** `DriverAPI.inc` contains no barrier, no layout, no semaphore and no queue: `grep -n -i "barrier" DriverAPI.inc` finds nothing. The contract is GL's: commands execute in order, and each driver makes that true.

- **Vulkan** tracks a `VulkanLayout` per texture subresource (`UNDEFINED`, `FRAG_READ`, `COLOR_ATTACHMENT`, `DEPTH_SAMPLER`, `PRESENT`, …, [`utils/Image.h` L31][vk-layouts]) and inserts `vkCmdPipelineBarrier` image barriers on transition ([`utils/Image.cpp` L165][vk-image-barrier]); buffer updates through `VulkanBufferProxy` insert their own transfer barriers. This is [automatic state tracking][concept-autotrack] with per-resource barriers, the model NVRHI and wgpu also use.
- **Metal** relies on Metal's default hazard tracking; `MetalResourceTracker` only keeps resources alive per command buffer ([`MetalResourceTracker.h` L28–L32][mtl-tracker]).
- **WebGPU** gets tracking from Dawn; **OpenGL** from the GL driver.
- **Render graph above, not inside.** The engine's `FrameGraph` (a `DependencyGraph` with culling, [`framegraph.md`][fg-note]) orders passes, allocates/aliases transient textures and decides each pass's clear/discard flags. It emits _no_ barriers: what it knows about producers and consumers reaches the backend only as `RenderPassFlags` and texture usage. Compare [render graphs][concept-rg].
- **CPU↔GPU.** `createFence`/`getFenceStatus`/`fenceWait` and `createSync` (exportable sync) are the only fences; `finish()` drains. On Vulkan, `VulkanCommands` chains every submitted command buffer with a `VkSemaphore` — _"This creates a guarantee of in-order execution."_ ([`VulkanCommands.h` L186–L194][vk-commands]) — and recycles fences. No timeline semaphores are exposed.

## Commands and submission

- **One recording thread, one execution thread.** The engine thread records into a `CircularBuffer`; `flush()` hands the filled segment to `CommandBufferQueue`, a _"producer-consumer command queue that uses a CircularBuffer as main storage"_ ([`CommandBufferQueue.h` L36][cbq]). The driver thread (`FEngine::loop`, [`Engine.cpp`][engine-cpp]) executes each segment by walking the `Command` records and calling the dispatch thunks. `CommandStream` asserts single-producer use in debug builds (_"CircularBuffer can only be written from a single thread"_, [`CommandStream.h` L243–L250][cmdstream-thread]). Multithreaded recording is therefore not offered at this layer; the engine parallelizes the _high-level_ work (culling, command sorting in `RenderPass`) and serializes into one stream.
- **Sizing.** `Engine::Config::commandBufferSizeMB` defaults to 3 MiB ([`Engine.h` L245–L255][engine-h]); the root CMake default for the minimum command-buffer size is 2 MiB (`FILAMENT_MIN_COMMAND_BUFFERS_SIZE_IN_MB`).
- **No threading builds.** With `UTILS_HAS_THREADING` off (WASM), the engine creates the driver inline and executes the stream on the same thread ([`Engine.cpp` L185–L187][engine-nothread]) — the command stream remains, the thread does not.
- **Native command buffers are hidden.** On Vulkan, `VulkanCommands::get()` returns the "current" `VkCommandBuffer`, `flush()` submits it ([`VulkanCommands.h` L186–L240][vk-commands]); a second, protected queue exists for DRM content. No async-compute or copy queue is exposed.
- **Render passes are explicit**: `beginRenderPass(RenderTargetHandle, RenderPassParams)` / `nextSubpass()` / `endRenderPass()`. Draws happen only inside a pass; `blit`, `resolve`, `readPixels` outside.
- **Indirect / GPU-driven work: not applicable.** There is no `drawIndirect`, no multi-draw, no indirect dispatch in `DriverAPI.inc` (`draw2`, `drawArrays`, `dispatchCompute` only). GPU-driven rendering is outside Filament's design envelope.

## Presentation and device lifecycle

- **Swapchains** are created from an opaque `void* nativeWindow` plus `SWAP_CHAIN_CONFIG_*` flags (transparent, readable, sRGB, stencil, protected content, 4× MSAA; [`DriverEnums.h` L60–L112][driverenums-swap]); `createSwapChainHeadless(width, height, flags)` gives an offscreen target ([`DriverAPI.inc` L347–L354][driverapi-swap]). Platform specifics live in `Platform` subclasses (`PlatformEGLAndroid`, `VulkanPlatform`, `PlatformMetal`, `WebGPUPlatform*`).
- **Frame pacing** is a first-class concern on Android: `beginFrame(monotonic_clock_ns, refreshIntervalNs, frameId)`, `setPresentationTime`, `setFrameRate` (Android `ANativeWindow_setFrameRate` strategies), `setFrameScheduledCallback`/`setFrameCompletedCallback`, compositor-timing queries, and `skipFrame` when the GPU is behind.
- **Device loss: no recovery.** The only mechanism is `Driver::setUnrecoverableError()`, which _"will interrupt all pending fence waits and prevent further waits"_ ([`Driver.h`][driver-h]; implemented in [`DriverBase.h` L434–L441][driverbase-unrecoverable]). The engine calls it when a driver command throws on the driver thread, then rethrows the exception on the engine thread ([`Engine.cpp` L1663–L1667][engine-exception]). The WebGPU platform turns a non-`Destroyed` `DeviceLostReason` into a failed postcondition ([`WebGPUPlatform.cpp` L654–L666][wgpu-devicelost]); Metal logs command-buffer errors ([`MetalContext.mm` L122–L152][mtl-context]). Recreating the device means recreating the `Engine`. See [device loss][concept-devicelost].
- **Headless** works through `createSwapChainHeadless` and the `NOOP` backend; CI-style software rendering is documented for SwiftShader and Mesa (_"We have tested swiftshader and Mesa for software rasterization on the Vulkan/GL backends."_ — [`BUILDING.md` L522][building]).

## Portability and hardware floor

| Backend        | Floor in this tree                                                                                                                                                              |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| OpenGL ES / GL | ES 3.0 (`FEATURE_LEVEL_1`, default); ES 2.0 limited support at `FEATURE_LEVEL_0` since `v1.36.0` (2023-05-15, [`RELEASE_NOTES.md` L719][relnotes-es2]); desktop GL 4.1; WebGL 2 |
| Vulkan         | `FVK_REQUIRED_VERSION_MAJOR/MINOR = 1/1` ([`VulkanConstants.h` L194–L195][vk-constants]) — the README still says "Vulkan 1.0" ([`README.md` L84–L91][readme-backends])          |
| Metal          | Probes `MTLGPUFamilyApple1…7` and `Common3`; framebuffer fetch only on Apple-family GPUs with `readWriteTextureSupport` ([`MetalDriver.mm` L1461–L1468][mtl-fbfetch])           |
| WebGPU         | Dawn on Android/Linux/macOS/Windows plus a WASM platform ([`webgpu/platform/`][wgpu-platform]); several entries are still stubs (`nextSubpass` is `//todo`)                     |

**Feature levels, not feature bits, for content.** `FeatureLevel` has four steps tied to GLES versions and texture-unit counts ([`DriverEnums.h` L155–L160][driverenums-fl]); materials declare a `featureLevel` and `matc` rejects features above it ([Materials guide § featureLevel][materials-doc]). Engine-level `getSupportedFeatureLevel()` arrived in `v1.26.0` (2022-08-31, [`RELEASE_NOTES.md` L890][relnotes-fl]). Finer capabilities are synchronous `is*Supported()` queries.

**Tile-based GPUs shape the render-pass API.** `RenderPassFlags` carries exactly the three bitmasks a tiler needs ([`DriverEnums.h` L1621–L1639][driverenums-rpflags]):

```cpp
struct RenderPassFlags {
    TargetBufferFlags clear;        // clear at the beginning; "This implies discard."
    TargetBufferFlags discardStart; // "Discarded buffers have uninitialized content"
    TargetBufferFlags discardEnd;   // "Discarded buffers' content becomes invalid"
};
```

Every backend lowers these to its cheapest form. Vulkan picks `loadOp = clear ? CLEAR : (discardStart ? DONT_CARE : LOAD)` and drops the store for `discardEnd` or lazily-allocated attachments ([`VulkanFboCache.cpp` L262–L276][vk-fbo]). OpenGL calls `glInvalidateFramebuffer` (or `glDiscardFramebufferEXT` on ES 2.0) at pass start and end ([`OpenGLDriver.cpp` L3943–L4044][gl-invalidate], [`OpenGLContext.cpp` L310–L345][glcontext-cpp]), with a workaround for Qualcomm drivers that _"invalidate buffers for the whole render pass even if glInvalidateFramebuffer() is called at the end of it"_ (same `Bugs` table, [`OpenGLContext.h`][glcontext-bugs]). `RenderPassParams::readOnlyDepthStencil` promises no depth writes so depth can be sampled in the same pass ([`DriverEnums.h` L1652–L1689][driverenums-rpparams]).

**Framebuffer fetch vs subpasses.** `RenderPassParams::subpassMask` marks color attachments re-read as `INPUT_ATTACHMENT` in a second subpass (_"For now only 2 subpasses are supported"_). Vulkan implements it with `vkCmdNextSubpass` ([`VulkanDriver.cpp` L2487–L2499][vk-nextsubpass]); OpenGL (`EXT_shader_framebuffer_fetch`, [`OpenGLDriver.cpp` L3050–L3053][gl-fbfetch]) and Metal (programmable blending) make `nextSubpass` a no-op because the shader reads the tile directly; Vulkan's `isFrameBufferFetchSupported()` returns `false` with a `TODO` left from the descriptor-set migration ([`VulkanDriver.cpp` L1820–L1824][vk-fbfetch]). This is one of the few places where the abstraction visibly leaks per backend. See [render passes and tile-based GPUs][concept-tbdr].

**Software rasterizers.** SwiftShader (Vulkan) and Mesa (llvmpipe/lavapipe) are named in [`BUILDING.md`][building]; the GL and Vulkan drivers have SwiftShader-specific code paths ([`OpenGLContext.cpp`][glcontext-cpp], [`VulkanPlatform.cpp`][vk-platform]).

## Tooling and validation

- **Own debug layer: partial.** Handle ages catch use-after-free and double-free; debug tags name every object; `FILAMENT_DEBUG_COMMANDS` can log or systrace every recorded command by name ([`Driver.h` L40–L50][driver-h]). There is no argument validation layer comparable to the Vulkan validation layers — the API is engine-private, so the engine is trusted.
- **Capture.** `startCapture`/`stopCapture` trigger RenderDoc/Xcode captures; `pushGroupMarker`/`insertEventMarker` become debug labels; Vulkan names render passes and shader modules after markers ([`vulkan_debugging.md`][vk-debug-note]).
- **`matdbg`** is a web-based material debugger that can show and live-edit the generated GLSL/ESSL/MSL per variant (`Driver::getShaderLanguages` exists for it, [`Driver.h`][driver-h]); `fgviewer` visualizes the frame graph.
- **Backend test suite.** `filament/backend/test/` renders against image expectations on every backend (render passes, MRT, MSAA swapchains, descriptor sets, push constants, feedback loops) — a portable conformance suite for the RHI itself.

## Overhead

- **Recording cost** is one placement-new of a `std::tuple` of moved arguments into a ring buffer per call, plus `sizeof(Command)` bump allocation; execution is one indirect call per command through a `Dispatcher` table copied by value _"because this removes one dereference when executing driver commands"_ ([`CommandStream.h` L281–L283][cmdstream-thread]).
- **Per-draw state cost** moves to the driver thread: the Vulkan driver hashes a 320-byte `PipelineKey` per state change ([`VulkanPipelineCache.h` L189–L219][vk-pipelinekey]) — a source comment marks a remaining `TODO: Hash only once in VulkanVertexBufferInfo`.
- **No reference counting in the API**; handles are POD. Destruction is a recorded `destroyX` command, so lifetime is ordered by the stream rather than by counts.
- **Measured numbers: none published for the backend.** The repo has `filament/benchmark/` (`benchmark_filament.cpp`) for engine internals but no published per-draw RHI figures; this survey found none to cite.

## API surface and ergonomics

Header sizes, measured with `wc -l filament/backend/include/backend/*.h filament/backend/include/private/backend/DriverAPI.inc filament/backend/include/private/backend/Driver.h` at the surveyed SHA: **4,992 lines** total, of which `DriverEnums.h` is 1,891 and `DriverAPI.inc` 766. `grep -c '^DECL_DRIVER_API' DriverAPI.inc` counts **150** API entries (50 synchronous).

- **C++ only, not a C ABI.** The API is X-macros over C++17 types (`utils::FixedCapacityVector`, `std::variant`, `utils::Invocable`, move-only `BufferDescriptor`), and the `DriverApi` is an inline-only class generated by the preprocessor. Binding it from D would mean re-implementing the command stream, not linking to it.
- **Handle model** is clean and transferable: 32-bit typed handles with age bits, pool-backed, created asynchronously.
- **Closed vocabulary.** Adding a feature means editing `DriverAPI.inc` and every driver; there is no extension mechanism. That is a strength for a single engine and the main reason this is an _engine_ RHI.
- **Ease of use** is high for what it covers: no barriers, no layouts, no pipeline objects, no command-buffer lifetimes; the cost is that every such decision is made inside each driver.

---

## Strengths

- **The `DriverAPI.inc` X-macro pattern** gives a single source of truth for the API, the recorder, the dispatcher and the driver interface; adding a call is one edit plus one implementation per backend.
- **Asynchronous handle creation** (`createXS` on the caller, `createXR` on the driver thread) lets the engine use objects immediately with zero synchronization — directly reusable in any deferred RHI.
- **Tile-friendly render passes**: clear/discardStart/discardEnd per attachment, read-only depth, lazily-allocated transient attachments, two-subpass/framebuffer-fetch support — the mobile essentials in a few fields.
- **Truly portable floor**: one renderer runs on GLES 2.0/3.0 phones, WebGL 2, Vulkan, Metal and WebGPU, backed by a cross-backend image-comparison test suite.
- **Offline, closed shader set**: `matc` precompiles every variant for every API, so runtime cost is pipeline creation only, with prewarm and blob caching for that.
- **Driver-bug knowledge is encoded**, not tribal: the `Bugs` table documents vendor-specific workarounds with explanations.

## Weaknesses

- **Single-threaded recording**: one command stream, one producer; no parallel command-buffer recording, no secondary command buffers.
- **No modern GPU features**: no bindless, no buffer device addresses, no indirect/multi-draw, no async compute or copy queues, no mesh shaders or ray tracing — the GLES floor sets the ceiling.
- **Pipelines from state hashing** reintroduce the first-draw hitch the explicit APIs were designed to remove; prewarm is opt-in and Vulkan-only.
- **Implicit synchronization inside each driver** means the frame graph's knowledge of dependencies is thrown away at the backend boundary and re-derived per resource.
- **Uneven backends**: WebGPU still has `//todo` entry points; Vulkan reports no framebuffer fetch; documentation lags the code (`Vulkan 1.0` in README vs 1.1 required; `matc --api` docs list two of four APIs).
- **No device-loss recovery**: an unrecoverable error stops the engine.
- **C++-template/macro API** is not bindable over a C ABI.

## Key design decisions and trade-offs

| Decision                                                         | Rationale                                                                             | Trade-off                                                                                |
| ---------------------------------------------------------------- | ------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------- |
| Record every call into a ring buffer for a driver thread         | Takes GL/driver CPU cost off the engine thread on mobile                              | Extra copy per call; single producer; synchronous queries must bypass the stream         |
| X-macro `DriverAPI.inc` expanded into driver, recorder, dispatch | One source of truth; zero-cost dispatch generation                                    | Macro-heavy, C++-only; no third-party extension                                          |
| Handle allocated synchronously, object constructed later         | Engine never waits on driver for creation                                             | Object errors surface late, on the driver thread                                         |
| `PipelineState` POD, pipelines built lazily per driver           | Fits an immediate-mode renderer; GL-native                                            | Hash per bind; first-draw compile hitch; needs prewarm/blob cache                        |
| Vulkan-style descriptor sets (`v1.55.0`, 2024-10-21), 4 sets max | Maps 1:1 to Vulkan/Metal argument buffers/WebGPU bind groups; frequency-split binding | GL must emulate them; still slot-based, no bindless                                      |
| No barriers or layouts in the API                                | Keeps engine code backend-agnostic and GL-shaped                                      | Each driver re-tracks per-resource state; frame-graph knowledge is lost                  |
| Render-pass clear/discard masks + `subpassMask`                  | Minimal set that lets tilers avoid DRAM load/store                                    | Two-subpass limit; framebuffer fetch support differs per backend                         |
| GLES-named `FeatureLevel` ladder                                 | Content authors target a small number of tiers; `matc` enforces them                  | Coarse; modern capabilities are invisible to content                                     |
| Offline `matc` cross-compilation from GLSL via SPIR-V            | No runtime shader compiler on device; one source for six languages                    | Toolchain (glslang, spirv-opt, SPIRV-Cross, Tint) must match the runtime version exactly |

## Relevance to sparkles

sparkles today drives Vulkan directly (`libs/vulkan`, the `libs/ui-vulkan` 2D canvas renderer) from D-authored SPIR-V, on desktop, Android and lavapipe. What a D RHI should take from Filament:

- **Borrow the X-macro idea in D form**: one declarative list of commands (a D `enum`/`struct` list processed by `static foreach` and mixins) generating the recorder, the dispatcher and the backend interface — D does this without a preprocessor and with type checking.
- **Borrow `createXS`/`createXR`**: reserve handles synchronously, construct GPU objects later; pairs well with typed 32-bit handles with age bits.
- **Borrow `RenderPassFlags`** (clear/discardStart/discardEnd) and lazily-allocated transient attachments verbatim for Android tilers; they cost three bitmasks.
- **Avoid** a hashed-state pipeline model and backend-internal barrier tracking if the RHI targets modern hardware: a 2D canvas has a tiny, known pipeline set that can be created up front, and the frame structure is known well enough to emit barriers explicitly (see [the NGA proposal][nga] and [comparison][comparison]).
- **Avoid** a single-producer stream if UI rendering will be recorded from several threads; Filament gets away with it because its high-level renderer is the only producer.

## Sources

- [google/filament repository][repo] at [`4e2df5e…`][repo-sha]
- [`filament/backend/include/private/backend/DriverAPI.inc` — the command vocabulary][driverapi]
- [`filament/backend/include/private/backend/CommandStream.h` — recorder expansion][cmdstream]
- [`filament/backend/include/private/backend/Driver.h` — driver interface, `S`/`R` split][driver-h]
- [`filament/backend/include/private/backend/HandleAllocator.h` — handle pools][handlealloc]
- [`filament/backend/include/backend/DriverEnums.h` — limits, feature levels, descriptor sets, render passes][driverenums]
- [`filament/backend/include/backend/PipelineState.h`][pipelinestate]
- [`filament/backend/src/vulkan/VulkanPipelineCache.h` / `.cpp` — pipeline key, prewarm][vk-pipelinekey]
- [`filament/backend/src/vulkan/VulkanFboCache.cpp` — load/store mapping][vk-fbo]
- [`filament/backend/src/vulkan/VulkanCommands.h` — submission chain][vk-commands]
- [`filament/backend/src/opengl/OpenGLContext.h` — driver bug table][glcontext-bugs]
- [`filament/backend/src/opengl/OpenGLDriver.cpp` — invalidate, framebuffer fetch][gldriver]
- [`filament/backend/src/metal/MetalDriver.mm` — programmable blending][mtldriver]
- [`libs/filamat/src/GLSLPostProcessor.cpp` — SPIR-V → GLSL/MSL/WGSL][glslpp]
- [`RELEASE_NOTES.md` — descriptor sets (`v1.55.0`), ES 2.0 (`v1.36.0`), feature levels (`v1.26.0`)][relnotes]
- [Filament release `v1.55.0` (2024-10-21)][release-1550]
- [Filament Materials guide (`featureLevel`, `matc`)][materials-doc]
- [`docs_src/src_mdbook/src/notes/framegraph.md` — FrameGraph][fg-note]
- Related in this tree: [concepts][concepts-rhi] · [comparison][comparison] · [No Graphics API][nga] · [Godot RenderingDevice][godot] · [Unreal RHI][unreal] · [SPIRV-Cross][spirv-cross] · [Tint][tint]

<!-- References -->

[repo]: https://github.com/google/filament
[repo-sha]: https://github.com/google/filament/tree/4e2df5e24d745a332faacccd5dd10660f232e514
[license]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/LICENSE
[readme]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/README.md
[readme-backends]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/README.md#L84-L91
[building]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/BUILDING.md#L522
[relnotes]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/RELEASE_NOTES.md
[relnotes-ds]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/RELEASE_NOTES.md#L436
[relnotes-es2]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/RELEASE_NOTES.md#L719
[relnotes-fl]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/RELEASE_NOTES.md#L890
[relnotes-pc]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/RELEASE_NOTES.md#L158
[release-1550]: https://github.com/google/filament/releases/tag/v1.55.0
[docs-site]: https://google.github.io/filament/Filament.html
[materials-doc]: https://google.github.io/filament/Materials.md.html
[fg-note]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/docs_src/src_mdbook/src/notes/framegraph.md
[ai-context]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/docs_src/src_mdbook/src/notes/AI_CONTEXT.md#L17
[vk-debug-note]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/docs_src/src_mdbook/src/notes/vulkan_debugging.md
[backend-dir]: https://github.com/google/filament/tree/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend
[private-readme]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/README.md
[driverapi]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/DriverAPI.inc
[driverapi-howto]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/DriverAPI.inc#L19-L39
[driverapi-swap]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/DriverAPI.inc#L347-L354
[driverapi-ds]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/DriverAPI.inc#L358-L363
[driverapi-bind]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/DriverAPI.inc#L548-L597
[driver-h]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/Driver.h
[driver-sr]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/Driver.h#L137-L139
[cmdstream]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/CommandStream.h
[cmdstream-macros]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/CommandStream.h#L212-L241
[cmdstream-thread]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/CommandStream.h#L243-L283
[cbq]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/CommandBufferQueue.h#L36
[handlealloc]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/HandleAllocator.h
[handlealloc-sizes]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/private/backend/HandleAllocator.h#L47-L52
[handle-h]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/Handle.h
[driverenums]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h
[driverenums-swap]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L60-L112
[driverenums-limits]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L113-L146
[driverenums-fl]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L155-L160
[driverenums-backend]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L179-L186
[driverenums-lang]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L217-L225
[driverenums-dsl]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L511-L545
[driverenums-usage]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L587-L601
[driverenums-dslayout]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L1455-L1458
[driverenums-rpflags]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L1621-L1639
[driverenums-rpparams]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/DriverEnums.h#L1652-L1689
[pipelinestate]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/PipelineState.h
[pipelinestate-struct]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/PipelineState.h#L37-L47
[platform-blob]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/include/backend/Platform.h#L515-L552
[driverbase-unrecoverable]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/DriverBase.h#L434-L441
[test-triangle]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/test/test_MissingRequiredAttributes.cpp#L64-L107
[vkdriver]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanDriver.cpp
[vk-fbfetch]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanDriver.cpp#L1820-L1824
[vk-nextsubpass]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanDriver.cpp#L2487-L2499
[vk-fbo]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanFboCache.cpp#L262-L276
[vk-pipelinekey]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanPipelineCache.h#L189-L219
[vk-prewarm]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanPipelineCache.cpp#L292-L322
[vk-commands]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanCommands.h#L186-L240
[vk-constants]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanConstants.h#L194-L195
[vk-buffercache]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanBufferCache.h
[vk-stagepool]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanStagePool.h#L209-L211
[vk-dscache]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanDescriptorSetCache.h
[vk-texture-lazy]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanTexture.cpp#L178
[vk-texture-lazy2]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/VulkanTexture.cpp#L495
[vk-layouts]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/utils/Image.h#L31
[vk-image-barrier]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/utils/Image.cpp#L165
[vk-platform]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/vulkan/platform/VulkanPlatform.cpp
[gldriver]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/opengl/OpenGLDriver.cpp
[gl-fbfetch]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/opengl/OpenGLDriver.cpp#L3050-L3053
[gl-invalidate]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/opengl/OpenGLDriver.cpp#L3943-L4044
[glcontext-bugs]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/opengl/OpenGLContext.h#L221-L309
[glcontext-cpp]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/opengl/OpenGLContext.cpp#L310-L345
[gl-ds]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/opengl/GLDescriptorSet.h
[mtldriver]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/metal/MetalDriver.mm
[mtl-fbfetch]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/metal/MetalDriver.mm#L1461-L1468
[mtl-handles]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/metal/MetalHandles.h#L536
[mtl-tracker]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/metal/MetalResourceTracker.h#L28-L32
[mtl-context]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/metal/MetalContext.mm#L122-L152
[wgpu-platform]: https://github.com/google/filament/tree/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/webgpu/platform
[wgpu-devicelost]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/backend/src/webgpu/platform/WebGPUPlatform.cpp#L654-L666
[engine-cpp]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/src/details/Engine.cpp
[engine-nothread]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/src/details/Engine.cpp#L185-L187
[engine-exception]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/src/details/Engine.cpp#L1663-L1667
[engine-h]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/filament/include/filament/Engine.h#L245-L255
[engineenums]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/libs/filabridge/include/private/filament/EngineEnums.h#L39-L43
[variant-h]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/libs/filabridge/include/private/filament/Variant.h#L30-L33
[glslpp]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/libs/filamat/src/GLSLPostProcessor.cpp
[glslpp-msl]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/libs/filamat/src/GLSLPostProcessor.cpp#L413-L427
[glslpp-argbuf]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/libs/filamat/src/GLSLPostProcessor.cpp#L451-L469
[glslpp-wgsl]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/libs/filamat/src/GLSLPostProcessor.cpp#L591-L660
[matc-cli]: https://github.com/google/filament/blob/4e2df5e24d745a332faacccd5dd10660f232e514/tools/matc/src/matc/CommandlineConfig.cpp#L331-L341
[concepts-rhi]: ./concepts.md#render-hardware-interface-rhi
[tiers]: ./concepts.md#abstraction-tiers
[concept-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[concept-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[concept-binding]: ./concepts.md#binding-models
[concept-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[concept-xc]: ./concepts.md#shader-cross-compilation
[concept-autotrack]: ./concepts.md#automatic-state-tracking
[concept-rg]: ./concepts.md#render-graphs
[concept-tbdr]: ./concepts.md#render-passes-and-tile-based-gpus
[concept-devicelost]: ./concepts.md#device-loss
[comparison]: ./comparison.md
[nga]: ./no-graphics-api/index.md
[godot]: ./godot-rendering-device.md
[unreal]: ./unreal-rhi.md
[spirv-cross]: ../shading-languages/spirv-cross.md
[tint]: ../shading-languages/tint.md
