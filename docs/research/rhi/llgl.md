# LLGL — Low Level Graphics Library (C++11, with a generated C99 wrapper)

A single-author, BSD-licensed C++11 abstraction over Direct3D 11/12, Vulkan, OpenGL/GLES/WebGL
and Metal that keeps the GL/D3D11 programming model (bind, draw, the library handles layouts)
while exposing resource heaps and pipeline layouts, and ships a generated C99 API that is the
easiest of all surveyed RHIs to bind from D.

| Field                 | Value                                                                                                                                                                  |
| --------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Language**          | C++11 core (newer features only behind guards, [`AGENTS.md`][agents]); generated C99, C# and Go wrappers                                                               |
| **License**           | BSD 3-Clause ([`LICENSE.txt`][license])                                                                                                                                |
| **Repository**        | [LukasBanana/LLGL][repo]                                                                                                                                               |
| **Documentation**     | [`README.md`][readme], [Getting Started][getting-started], [Doxygen reference][doxygen], [wrapper notes][wrappers-doc], [ChangeLog v0.05][changelog]                   |
| **Key authors**       | Lukas Hermanns                                                                                                                                                         |
| **Category**          | `tracked cross-API RHI` ([tiers](./concepts.md#abstraction-tiers)) — layouts and transitions are automatic; shader-write hazards are explicit                          |
| **Backends**          | Direct3D 12, Direct3D 11, Vulkan, OpenGL (desktop), OpenGLES 3, WebGL, Metal, plus a Null renderer; renderer IDs also reserve WebGPU, D3D9, D3D10 (no backend in tree) |
| **Hardware floor**    | D3D11-class: GL 3.x/4.x or GLES 3, Vulkan 1.0, D3D11; features beyond that are capability-queried                                                                      |
| **Revision surveyed** | `301c10a631b9850ee9a95bed2de8825d06a7aad4` (2026-12-06); README version "0.05 Beta"                                                                                    |

---

## Overview

### What it solves

LLGL lets one C++ (or C, C#, Go) program render through whichever API the platform offers,
from WebGL in a browser to D3D12, with a single command-buffer API. It deliberately spans
legacy and modern APIs, so its model is the intersection: a render system creates resources,
pipeline layouts and pipeline states; a command buffer records binds and draws between
`Begin`/`End` and render passes; the backend inserts image-layout transitions and resource
state changes itself.

### Design philosophy

> "LLGL aims to be a thin abstraction layer for a wide variety of modern and legacy rendering
> APIs as well as a multitude of platforms targeting both desktop and mobile." —
> [`README.md`][readme]

> "LLGL provides close coupling with the underlying APIs for a rich feature set while also
> simplifying architectural hurdles." — [`README.md`][readme]

The "simplifying architectural hurdles" half is what puts LLGL in the tracked tier: image
layouts, D3D12 resource states and render-pass compatibility are handled inside the backends.
The C99 wrapper is treated as primary, not an afterthought:

> "The C99 wrapper of LLGL is the primary wrapper and is required for all other language
> bindings as it acts as a straightforward interface of C functions and plain-old-data
> structures" — [`docu/Wrappers/README.md`][wrappers-doc]

## How it works

The C++ API lives in [`include/LLGL/`][include-cpp] (23,146 lines over all `.h` files including
`Utils/`, `Platform/`, `Backend/`, `Container/`); the C99 API in [`include/LLGL-C/`][include-c]
(32 headers, 3,150 lines, of which the generated `LLGLWrapper.h` with every enum and struct is
1,977). Each renderer is a separate shared library (`LLGL_Vulkan`, `LLGL_Direct3D12`, …) loaded
at run time by name (`RenderSystem::Load("Vulkan")` / `llglLoadRenderSystem("Vulkan")`), or
linked statically ([`AGENTS.md`][agents]). Vulkan is opt-in in CMake; the defaults are D3D11/12
and GL on Windows, Metal and GL on Apple, GL on Linux, GLES 3 on mobile, WebGL on Emscripten.

The C99 hello-triangle, abridged ([`examples/C99/HelloTriangle/HelloTriangle.c`][hello-c]):

```c
llglLoadRenderSystem("OpenGL");
LLGLSwapChain swapChain = llglCreateSwapChain(&swapChainDesc);
LLGLBuffer vertexBuffer = llglCreateBuffer(&vertexBufferDesc, vertices);
LLGLShader shaders[2] = { llglCreateShader(&vertShaderDesc), llglCreateShader(&fragShaderDesc) };
LLGLGraphicsPipelineDescriptor pipelineDesc = {
    .vertexShader      = shaders[0],
    .fragmentShader    = shaders[1],
    .renderPass        = llglGetRenderTargetRenderPass(LLGL_GET_AS(LLGLRenderTarget, swapChain)),
    .primitiveTopology = LLGLPrimitiveTopologyTriangleList,
};
LLGLPipelineState pipeline = llglCreateGraphicsPipelineState(&pipelineDesc);
LLGLCommandBuffer cmdBuffer = llglCreateCommandBuffer(&(LLGLCommandBufferDescriptor){ .flags = LLGLCommandBufferImmediateSubmit });
while (llglProcessSurfaceEvents() && !llglHasWindowQuit(window))
{
    llglBegin(cmdBuffer);
        llglSetVertexBuffer(vertexBuffer);
        llglBeginRenderPass(LLGL_GET_AS(LLGLRenderTarget, swapChain));
            llglSetViewport(&viewport);
            llglClear(LLGLClearColor, &clearColor);
            llglSetPipelineState(pipeline);
            llglDraw(3, 0);
        llglEndRenderPass();
    llglEnd();
    llglPresent(swapChain);
}
llglUnloadRenderSystem();
```

---

## Resources and memory

- **Objects owned by the render system.** `CreateBuffer`, `CreateTexture`, `CreateSampler`,
  `CreateResourceHeap`, … return raw pointers that are freed with `RenderSystem::Release(obj)`
  ([`RenderSystem.h`][rendersystem-h]); there is no reference counting.
- **Allocation is internal.** The Vulkan backend has its own manager — "Chunk: denotes a
  single Vulkan memory allocation … Block: … Region: denotes a sub-range inside a block"
  ([`VKDeviceMemoryManager.h`][vk-memmgr]) — and D3D12 places resources itself. There is no
  public heap, placement or aliasing API, and no buffer device address
  ([GPU pointers](./concepts.md#gpu-pointers-buffer-device-address)).
- **CPU access** is GL-shaped and lives on the render system, not the command buffer:
  `WriteBuffer`, `ReadBuffer`, `MapBuffer(buffer, CPUAccess)`, `MapBufferRange`,
  `UnmapBuffer` (C: `llglWriteBuffer`, `llglMapBuffer`, …), plus command-buffer
  `UpdateBuffer`, `CopyBuffer`, `CopyTextureFromBuffer`. Staging is hidden; persistent
  mapping is not a documented contract. See
  [upload paths](./concepts.md#upload-paths-rebar-uma-staging).
- **Textures** are created from a `TextureDescriptor` with `bindFlags`, which also decide the
  texture's default Vulkan image layout (below).

## Binding model

- **Pipeline layouts** (`PipelineLayoutDescriptor`, [`PipelineLayoutFlags.h`][layout-desc]) have
  four parts:
  - `heapBindings` — descriptors bound together through a `ResourceHeap`; "In Direct3D 12
    they are called "descriptor tables" and in Vulkan they are called "descriptor sets"";
  - `bindings` — individual descriptors set with `SetResource(slot, resource)`, whole
    resources only;
  - `staticSamplers` — immutable samplers;
  - `uniforms` — named scalars/vectors/matrices, written by index with `SetUniforms(first, data, size)` after the PSO resolves their offsets, mapped to push
    constants, root constants, GL uniforms or Metal inline bytes. The header spells out the
    portable limit: Vulkan's 128 bytes of push constants, "just enough for two
    UniformType::Float4x4 matrices", Metal's 4 KB and D3D12's 64-DWORD root signature.
- **Resource heaps** (`CreateResourceHeap`, `SetResourceHeap(heap, descriptorSet)`) hold N
  copies of the `heapBindings` layout, so one heap serves several frames or objects; each copy
  is a "descriptor set" index.
- **Layouts can be written as strings**: `LLGL::Parse("heap{ cbuffer(Scene@0):frag:vert }, sampler(smpl@3):frag, float4x4(WorldMatrix)")`
  produces a `PipelineLayoutDescriptor` ([`Utils/Parse.h`][parse-h]).
- **No bindless.** There is no unbounded array, no descriptor-indexing flag and no
  global heap in the public headers (no match for "bindless" or "unbounded" in
  `include/LLGL/*.h`). See [bindless and descriptor heaps](./concepts.md#bindless-and-descriptor-heaps).
- **Combined texture-samplers** are modelled explicitly for GL
  (`combinedTextureSamplers`), "Only supported with: OpenGL (Vulkan will be supported next)".

## Pipelines and shaders

- **PSOs** (`GraphicsPipelineDescriptor`) hold shaders per stage, vertex attributes, the
  optional pipeline layout ("If this is null, a default layout will be used that is only
  compatible with graphics pipelines that have no binding points";
  [`PipelineStateFlags.h`][pso-flags]), a `RenderPass` for format compatibility, and
  rasterizer/depth/stencil/blend state. Viewports, scissors, blend factors and stencil
  reference are dynamic. A `PipelineCache` (`CreatePipelineCache(blob)`) persists native
  caches.
- **Shaders are per-backend input.** `ShaderDescriptor` takes source or binary, as string or
  file (`ShaderSourceType::CodeString`, `CodeFile`, `BinaryBuffer`, `BinaryFile`;
  [`ShaderFlags.h`][shader-flags]); the backend compiles HLSL with D3DCompiler, GLSL with the
  driver, MSL with Metal, and needs SPIR-V for Vulkan. **There is no built-in
  cross-compiler**; the examples carry per-language variants, and a 2026 helper script
  translates HLSL with DXC/glslang offline ([`scripts/TranslateShaders.py`][translate-py]).
  See [shader cross-compilation](./concepts.md#shader-cross-compilation).
- **Reflection** is built in: `Shader::Reflect(ShaderReflection&)` returns resources and vertex
  attributes, via an in-house SPIR-V parser for Vulkan ([`sources/Renderer/SPIRV/`][spirv-dir]),
  D3D reflection and GL program introspection; "Since Metal needs a complete pipeline state
  for shader reflection, this function is only supported for compute shaders in the Metal
  backend" ([`Shader.h`][shader-h]).
- **Errors are reports**, not exceptions: `llglGetShaderReport`, `llglGetPipelineStateReport`,
  `llglHasReportErrors` in the hello triangle.

## Synchronization

- **Image layouts are automatic, with a "home layout" per texture.** The Vulkan backend
  derives a default layout from the bind flags — storage → `GENERAL`, sampled →
  `SHADER_READ_ONLY_OPTIMAL`, color attachment → `COLOR_ATTACHMENT_OPTIMAL`, … — and every
  operation that needs another layout transitions out and back
  (`TransitionToDefaultLayout`; [`VKTexture.cpp`][vk-texture]). D3D12 does the same with
  resource states: a buffer copy transitions to `COPY_DEST`/`COPY_SOURCE` and restores the
  previous states afterwards ([`D3D12CommandBuffer.cpp`][d3d12-copy]). This is
  [automatic state tracking](./concepts.md#automatic-state-tracking) without a tracker: no
  per-resource history, just a fixed resting state, at the price of round-trip barriers.
- **Shader-write hazards are explicit and coarse.** Two mechanisms
  ([`CommandBuffer.h`][cmd-barrier], [`PipelineLayoutFlags.h`][layout-desc]):
  `PipelineLayoutDescriptor::barrierFlags` (`StorageBuffer`, `StorageTexture`, `Storage`) —
  "applied to all affected resources before each draw and compute command" — or
  `ResourceBarrier(numBuffers, buffers, numTextures, textures)` for storage resources, a
  resource list with no states. "Only supported with: Direct3D 12, Direct3D 11, OpenGL,
  Vulkan. \todo Add support for Metal." Storage images never change layout (always
  `GENERAL`), so these are pure memory barriers. See
  [barriers](./concepts.md#barriers-resource-lists-vs-global).
- **Queues and fences.** One `CommandQueue` per render system (`GetCommandQueue()`), `Fence`
  objects (`CreateFence`, `Submit(fence)`, `WaitFence`); no timeline value is exposed
  ([timeline semaphores](./concepts.md#timeline-semaphores)).
- **No render graph.**

## Commands and submission

- **Command buffers** are created with flags ([`CommandBufferFlags.h`][cmdbuf-flags]):
  `ImmediateSubmit` (submitted at `End`, the GL-style default in examples), `MultiSubmit`
  (re-submittable), `Secondary` ("not fully supported in some backends and should only be used
  for experimental use"). Vulkan keeps a ring of native command buffers per LLGL command
  buffer (`VKCommandBufferRing`); GL has an immediate and a deferred (recorded, then replayed)
  implementation (`GLDeferredCommandBuffer`).
- **Multithreaded recording** is possible with one command buffer per thread; the C99
  wrapper tracks the current command buffer per thread (below).
- **Render passes** are objects (`RenderPass`, required by PSOs for compatibility) and are
  begun on a `RenderTarget` or swap chain (`BeginRenderPass(target, renderPass, clearValues)`);
  the Vulkan backend builds `VkRenderPass` objects (`VKRenderPass.cpp`), not dynamic rendering.
  There are no subpasses. See [render passes](./concepts.md#render-passes-and-tile-based-gpus).
- **Indirect**: `DrawIndirect`, `DrawIndexedIndirect` (multi-draw with stride),
  `DispatchIndirect`; `CommandBufferTier1` adds `DrawMesh`/`DrawMeshIndirect` and variable-rate
  shading ([`CommandBufferTier1.h`][tier1-h]). No count buffers, no indirect pipeline switches.
- **No async compute or copy queue** in the API: a single command queue.

## Presentation and device lifecycle

- **Swap chains** are created from a descriptor (resolution, color/depth formats as hints,
  sample count) and own or adopt a `Surface` (`Window`/`Canvas`); `SetVsyncInterval`,
  `Present`, `ResizeBuffers`. LLGL includes its own windowing layer (`Window`, `Display`,
  `Canvas` for mobile/web), with `llglProcessSurfaceEvents` driving the event loop.
- **Headless**: the `Null` renderer and offscreen `RenderTarget`s (C99 `Offscreen` example).
- **Device loss** is acknowledged in one place: the D3D12 swap chain's resize returns early on
  `DXGI_ERROR_DEVICE_REMOVED`/`DXGI_ERROR_DEVICE_RESET` with the comment "device resources
  will be destroyed and re-created" ([`D3D12SwapChain.cpp`][d3d12-lost]); there is no public
  device-lost API or callback, and `VK_ERROR_DEVICE_LOST` appears only in the result-to-string
  table (`VKCore.cpp`). See [device loss](./concepts.md#device-loss).

## Portability and hardware floor

- **Matrix** ([`README.md`][readme]): Windows (D3D12, D3D11, Vulkan, GL), UWP (D3D12, D3D11),
  Linux (Vulkan, GL), macOS (Vulkan via MoltenVK, GL, Metal), iOS (Vulkan, GL, Metal), Android
  (Vulkan, GLES), Wasm (WebGL). macOS has a "legacy mode to build LLGL for Mac OS X 10.6".
  Android needs NDK API level 21.
- **Floors.** The Vulkan instance accepts 1.0 and uses whatever the loader reports
  (`VKRenderSystem.cpp`); the model never assumes bindless, so D3D11 / GLES 3 hardware is the
  practical floor.
- **Capabilities** come from `RenderingCapabilities` (shading languages, formats, features,
  limits) per renderer.
- **Software rasterizers**: no special handling beyond a GL comment about "llvmpipe"
  (`GLContext.h`); lavapipe should work as an ordinary Vulkan 1.x device (not verified).
- **Tilers**: render-pass load/store ops exist; no subpasses, no framebuffer fetch.

## Tooling and validation

- **Own debug layer**: `RenderSystemFlags::DebugDevice` wraps every object in `Dbg*` proxies
  (`DbgRenderSystem`, `DbgCommandBuffer`, …; [`sources/Renderer/DebugLayer/`][debug-layer]) that
  validate arguments and state, and a `RenderingDebugger` collects errors, warnings and
  per-frame profiles (`RenderingDebugger.h`).
- Native debug names (`SetDebugName`, PSO `debugName`), debug groups, timer queries.
- Text `Report` objects carry shader/PSO compile logs to all language bindings.

## Overhead

- No published measurements in the repository.
- Costs by construction: virtual dispatch per command (C++ interfaces), an extra function call
  and thread-local lookup per command in the C99 wrapper, round-trip layout transitions around
  copies and attachments, and optional per-draw storage barriers if `barrierFlags` is set. The
  GL deferred command buffer adds a record-and-replay pass.

## API surface and ergonomics

- **Size.** `find include/LLGL -name '*.h' | xargs wc -l` = 23,146 lines; `wc -l
include/LLGL-C/*.h` = 3,150 lines over 32 headers.
- **Handle model.** C++: raw pointers to abstract interfaces with `IsInstanceOf` checks and
  `CastTo`; lifetime through `RenderSystem::Release`. C99: opaque handle structs
  (`LLGLBuffer`, `LLGLTexture`, …) and plain structs with designated-initializer-friendly
  layouts.
- **C99 wrapper design** ([`docu/Wrappers/README.md`][wrappers-doc]): generated by Python
  (`scripts/WrapperGen`, translators for C99, C# and Go; [`llgl_translator_c99.py`][wrappergen]);
  enums, structs and functions follow fixed prefixes (`LLGLTextureTypeTexture2D`,
  `LLGLTextureDescriptor`, `llglCreateBuffer`); overloads become `…Ext` variants; parameters
  carry `LLGL_ANNOTATE([count])` / `LLGL_ANNOTATE(NULL)` marshalling hints. Two pieces of
  implicit state: the current render system (`llglMakeRenderSystemCurrent(id)`, "similar to
  the OpenGL terminology of switching between contexts") and the current command buffer per
  thread — `llglBegin(cmd)` stores it in a `static thread_local` and every `llgl*` command
  uses it until `llglEnd()` ([`C99CommandBuffer.cpp`][c99-cmd],
  [`include/LLGL-C/CommandBuffer.h`][c99-cmd-h]).
- **Binding from D.** The most direct of the surveyed RHIs: plain C functions, POD structs,
  `stdint.h` types and opaque handles, so ImportC on `LLGL-C/LLGL.h` or a dstep-style binding
  works without vtables. Two cautions: the `thread_local` current command buffer interacts
  with D fibers (a fiber that migrates threads between `llglBegin` and `llglEnd` would record
  into the wrong buffer), and the wrapper generator's annotations would make a D translator
  (alongside C#/Go) a small addition. No D binding was found (web search, 2026-12-11).

## Strengths

- **Widest backend reach in one small, readable code base**, including WebGL, D3D11 and
  legacy macOS GL, with a Null renderer for tests.
- **Generated C99 API with marshalling annotations**, primary rather than secondary; C#, Go —
  and potentially D — follow from it.
- **Low ceremony**: automatic layouts/states, uniforms declared by name, string-parsed layouts, built-in
  windowing, reports instead of crashes.
- **Own debug layer** independent of native validation layers.
- **Permissive BSD-3 license** and C++11 portability.

## Weaknesses

- **No bindless, no GPU pointers, no placement/aliasing, no timeline fences, one queue** —
  the modern features [No Graphics API](./no-graphics-api/index.md) is built on are absent.
- **Home-layout transitions** cost round-trip barriers and hide where they happen.
- **No shader cross-compilation in the library**; each backend wants its own language.
- **Partial features across backends** (no `ResourceBarrier` on Metal, Metal reflection only
  for compute, combined samplers GL-only, secondary command buffers experimental).
- **Implicit global state in the C99 wrapper** (current render system, thread-local current
  command buffer).
- **Single maintainer, "0.05 Beta"** versioning; API breaks between versions (ChangeLog v0.05
  removed deprecated features).

## Key design decisions and trade-offs

| Decision                                                    | Rationale                                            | Trade-off                                                                |
| ----------------------------------------------------------- | ---------------------------------------------------- | ------------------------------------------------------------------------ |
| Span legacy (GL, D3D11, WebGL) and modern APIs              | Reach every platform from one API                    | Intersection model: no bindless, no pointers, no explicit memory         |
| Default ("home") layout per texture from its bind flags     | No state tracker, no user-visible layouts            | Transition-and-restore barriers around copies and attachments            |
| Explicit but stateless storage barriers (`ResourceBarrier`) | Only shader-write hazards need user input            | Coarse; not available on Metal                                           |
| Generated C99 wrapper as the primary binding layer          | One C ABI feeds C#, Go and any FFI                   | Thread-local and global "current" state in C                             |
| Renderers as runtime-loaded modules                         | Choose the API at run time; ship only what is needed | Module loading and per-module ABI; static builds need careful link order |
| No shader cross-compiler                                    | Keep the library small and dependency-free           | Applications must supply SPIR-V, HLSL, GLSL and MSL themselves           |

## Relevance to sparkles

- **Borrow the C99-wrapper method, not the API.** A generated C surface with POD
  descriptors, opaque handles and count/nullable annotations is a good template if a D RHI
  ever wants C callers; sparkles can generate it from D declarations instead of parsing C++.
- **Avoid implicit thread-local recording state**; sparkles' event loop uses fibers
  (`event-horizon`), where thread-local "current command buffer" is a hazard. Pass the
  command buffer explicitly.
- **The home-layout trick is a cheap baseline** for `libs/ui-vulkan`'s 2D canvas (sampled
  images rest in `SHADER_READ_ONLY_OPTIMAL`, attachments transition out and back), but
  `VK_KHR_unified_image_layouts` makes even that unnecessary on supporting drivers.
- **A Null renderer** is worth copying for unit tests that need a device without a GPU,
  alongside lavapipe for real rendering in CI.
- **LLGL is a ready-made fallback for GL/WebGL/D3D11 reach** if sparkles ever needs those; its
  C99 API could be bound with ImportC rather than reimplemented.

## Sources

- [LukasBanana/LLGL repository][repo] · [`README.md`][readme] · [`LICENSE.txt`][license] · [`AGENTS.md`][agents]
- [Doxygen reference][doxygen] · [Getting Started][getting-started] · [ChangeLog v0.05][changelog] · [Wrappers][wrappers-doc]
- [`include/LLGL/`][include-cpp] · [`CommandBuffer.h` — `ResourceBarrier`][cmd-barrier] · [`PipelineLayoutFlags.h`][layout-desc] · [`PipelineStateFlags.h`][pso-flags] · [`ShaderFlags.h`][shader-flags] · [`Shader.h`][shader-h] · [`RenderSystem.h`][rendersystem-h] · [`CommandBufferFlags.h`][cmdbuf-flags] · [`CommandBufferTier1.h`][tier1-h] · [`Utils/Parse.h`][parse-h]
- [`include/LLGL-C/`][include-c] · [`include/LLGL-C/CommandBuffer.h`][c99-cmd-h] · [`wrapper/C99/C99CommandBuffer.cpp`][c99-cmd] · [`scripts/WrapperGen/llgl_translator_c99.py`][wrappergen]
- [`examples/C99/HelloTriangle/HelloTriangle.c`][hello-c]
- [Vulkan backend: `VKTexture.cpp`][vk-texture] · [`VKDeviceMemoryManager.h`][vk-memmgr] · [`sources/Renderer/SPIRV/`][spirv-dir]
- [D3D12 backend: `D3D12CommandBuffer.cpp`][d3d12-copy] · [`D3D12SwapChain.cpp`][d3d12-lost]
- [`sources/Renderer/DebugLayer/`][debug-layer] · [`scripts/TranslateShaders.py`][translate-py]
- Related: [Diligent](./diligent.md) · [sokol_gfx](./sokol-gfx.md) · [bgfx](./bgfx.md) · [SDL_GPU](./sdl-gpu.md) · [Comparison](./comparison.md) · [D landscape](./d-landscape.md)

<!-- References -->

[repo]: https://github.com/LukasBanana/LLGL/tree/301c10a631b9850ee9a95bed2de8825d06a7aad4
[readme]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/README.md
[license]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/LICENSE.txt
[agents]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/AGENTS.md
[doxygen]: https://llgl.sourceforge.io/docu/html/
[getting-started]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/docu/GettingStarted/README.md
[changelog]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/docu/ChangeLog/ChangeLog-v0.05.md
[wrappers-doc]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/docu/Wrappers/README.md
[include-cpp]: https://github.com/LukasBanana/LLGL/tree/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL
[include-c]: https://github.com/LukasBanana/LLGL/tree/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL-C
[cmd-barrier]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/CommandBuffer.h#L499-L540
[layout-desc]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/PipelineLayoutFlags.h#L476-L546
[pso-flags]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/PipelineStateFlags.h#L784-L790
[shader-flags]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/ShaderFlags.h#L59-L65
[shader-h]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/Shader.h#L40-L64
[rendersystem-h]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/RenderSystem.h
[cmdbuf-flags]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/CommandBufferFlags.h#L120-L153
[tier1-h]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/CommandBufferTier1.h
[parse-h]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL/Utils/Parse.h
[c99-cmd-h]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/include/LLGL-C/CommandBuffer.h#L18-L47
[c99-cmd]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/wrapper/C99/C99CommandBuffer.cpp#L24-L41
[wrappergen]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/scripts/WrapperGen/llgl_translator_c99.py
[hello-c]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/examples/C99/HelloTriangle/HelloTriangle.c
[vk-texture]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/sources/Renderer/Vulkan/Texture/VKTexture.cpp#L375-L398
[vk-memmgr]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/sources/Renderer/Vulkan/Memory/VKDeviceMemoryManager.h#L26-L32
[spirv-dir]: https://github.com/LukasBanana/LLGL/tree/301c10a631b9850ee9a95bed2de8825d06a7aad4/sources/Renderer/SPIRV
[d3d12-copy]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/sources/Renderer/Direct3D12/Command/D3D12CommandBuffer.cpp#L179-L186
[d3d12-lost]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/sources/Renderer/Direct3D12/D3D12SwapChain.cpp#L449-L453
[debug-layer]: https://github.com/LukasBanana/LLGL/tree/301c10a631b9850ee9a95bed2de8825d06a7aad4/sources/Renderer/DebugLayer
[translate-py]: https://github.com/LukasBanana/LLGL/blob/301c10a631b9850ee9a95bed2de8825d06a7aad4/scripts/TranslateShaders.py
