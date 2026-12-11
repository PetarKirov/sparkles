# SDL GPU (C)

SDL3's cross-platform GPU API: a C ABI over Vulkan, Direct3D 12, Metal and (unreleased, SDL 3.6) WebGPU. It tracks
resource state on its own, puts `cycle` flags where other APIs put barriers, and fixes the binding model to per-stage
slots, so an application never writes a barrier, a descriptor set or a root signature.

| Field             | Value                                                                                                                                                                                                                                   |
| ----------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C (C99 public header; Objective-C for the Metal backend)                                                                                                                                                                                |
| License           | zlib                                                                                                                                                                                                                                    |
| Repository        | [libsdl-org/SDL][repo] (`include/SDL3/SDL_gpu.h`, `src/gpu/`)                                                                                                                                                                           |
| Documentation     | [SDL3 wiki: CategoryGPU][wiki] · the header's own doc comments · [SDL_gpu_examples][examples]                                                                                                                                           |
| Key authors       | Evan Hemsley (project lead), Caleb Cornett (co-designer, Metal and console ports), Ethan Lee, Andrei Alexeyev, Bart van der Werf; Ryan C. Gordon wrote the original API proposal ([commit credits][commit])                             |
| Category          | [tracked cross-API RHI][tiers]                                                                                                                                                                                                          |
| Backends          | Vulkan, Direct3D 12 (incl. Xbox GDK), Metal, WebGPU (in tree, marked "since SDL 3.6.0"), a `PRIVATE` slot for NDA console backends; OpenXR integration (`src/gpu/xr/`)                                                                  |
| Hardware floor    | Vulkan 1.0 + `VK_KHR_swapchain`, `VK_KHR_maintenance1` and six core features; D3D12 feature level 11_0 + resource binding tier 2 (tier 1 opt-in); Metal: macOS 10.14 Apple Silicon or Mac2 family, iOS/tvOS 13 A9+ ([header][h-sysreq]) |
| Revision surveyed | [`4578269dbafef4b8bad41f42297d8516e5d1b223`][repo] (2026-12-11; `SDL_version.h` says 3.5.0, the development line for 3.6)                                                                                                               |

> [!NOTE]
> This page studies SDL GPU as an _API design_. For SDL3's windowing and event layer (the `SDL_Window` a swapchain is
> claimed for) see the window-system-integration deep-dive [SDL3][wsi-sdl3].

---

## Overview

### What it solves

SDL GPU exists so that a small team can target every modern platform, consoles included, through one C API at roughly
"Metal / D3D11 with compute" difficulty. The project lead wrote FNA's Vulkan backend first and found the explicit APIs
too heavy for the games FNA serves; SDL GPU replaced that backend ([SIGGRAPH 2025 panel][panel]). Its predecessor in
spirit is Moonside Games' Refresh library ([MoonsideGames/Refresh][refresh]), whose concepts (cycling, transfer buffers,
copy passes) SDL GPU carries.

The original plan by Ryan C. Gordon pitched a different shape — a single SDL bytecode shader format converted at
runtime ([icculus' proposal][icculus]). What shipped instead (August 2024, SDL 3.2) takes per-backend shader formats,
and that reversal is the most consequential design decision in the project (see
[Pipelines and shaders](#pipelines-and-shaders)).

### Design philosophy

The header states the target audience and, unusually for an RHI, the audience it turns away
([`SDL_gpu.h`][h-overview]):

> _"The GPU API targets a feature set with a wide range of hardware support and ease of portability. It is designed so
> that the app won't have to branch itself by querying feature support. If you need cutting-edge features with limited
> hardware support, this API is probably not for you."_

Two rules from the project lead explain the omissions ([SIGGRAPH 2025 panel][panel]): _"we only include an extension if
it has like a 99% support rate"_, and on bindless, _"So if we add bindless, now there's two ways to do something,
right?"_ — the API keeps one way to do each thing. The shader decision is argued in Hemsley's
[Layers All The Way Down][layers] (2024-07-01): _"a solution that doesn't exist is the least portable of all."_

---

## How it works

One public header, [`include/SDL3/SDL_gpu.h`][h] (5,167 lines, 97 `extern SDL_DECLSPEC` functions; counted with
`wc -l` and `grep -c '^extern SDL_DECLSPEC'`), a dispatch layer `src/gpu/SDL_gpu.c` (3,705 lines) that validates in debug
mode and forwards through a function table declared in `src/gpu/SDL_sysgpu.h`, and one file per backend:
`SDL_gpu_vulkan.c` (13,676 lines), `SDL_gpu_d3d12.c` (10,158), `SDL_gpu_metal.m` (4,776), `SDL_gpu_webgpu.c` (6,018).
The backend is picked at device creation from the shader formats the application says it can supply, in the order
Metal, D3D12, Vulkan, WebGPU ([`SDL_gpu.c` backend table][c-backends]).

The object set is small: `SDL_GPUDevice`, `SDL_GPUBuffer`, `SDL_GPUTransferBuffer`, `SDL_GPUTexture`, `SDL_GPUSampler`,
`SDL_GPUShader`, `SDL_GPUGraphicsPipeline`, `SDL_GPUComputePipeline`, `SDL_GPUCommandBuffer`, three pass handles
(`SDL_GPURenderPass`, `SDL_GPUComputePass`, `SDL_GPUCopyPass`) and `SDL_GPUFence`. A clear-the-window frame, from the
repository's own test ([`test/testgpu_simple_clear.c`][t-clear]):

```c
SDL_GPUCommandBuffer *cmdbuf = SDL_AcquireGPUCommandBuffer(gpu_device);
SDL_GPUTexture *swapchainTexture;
if (!SDL_WaitAndAcquireGPUSwapchainTexture(cmdbuf, state->windows[0], &swapchainTexture, NULL, NULL)) { /* … */ }
if (swapchainTexture != NULL) {
    SDL_GPUColorTargetInfo color_target_info;
    SDL_zero(color_target_info);
    color_target_info.texture = swapchainTexture;
    color_target_info.clear_color.r = /* … */;
    color_target_info.load_op = SDL_GPU_LOADOP_CLEAR;
    color_target_info.store_op = SDL_GPU_STOREOP_STORE;
    SDL_GPURenderPass *renderPass = SDL_BeginGPURenderPass(cmdbuf, &color_target_info, 1, NULL);
    SDL_EndGPURenderPass(renderPass);
    SDL_SubmitGPUCommandBuffer(cmdbuf);
} else {
    SDL_CancelGPUCommandBuffer(cmdbuf); /* swapchain unavailable (minimized, too many frames in flight) */
}
```

The device was created with `SDL_CreateGPUDevice(formats, debug_mode, NULL)` and bound to the window with
`SDL_ClaimWindowForGPUDevice`. A draw adds `SDL_BindGPUGraphicsPipeline`, `SDL_BindGPUVertexBuffers`,
`SDL_BindGPUFragmentSamplers`, `SDL_PushGPUVertexUniformData` and `SDL_DrawGPUPrimitives` inside the pass.

---

## Resources and memory

- **Objects, not pointers.** Buffers and textures are opaque handles created with usage flags
  (`SDL_GPU_BUFFERUSAGE_VERTEX | INDEX | INDIRECT | GRAPHICS_STORAGE_READ | COMPUTE_STORAGE_READ | COMPUTE_STORAGE_WRITE`,
  and the texture equivalents including `COMPUTE_STORAGE_SIMULTANEOUS_READ_WRITE`) ([`SDL_gpu.h`][h-usage]). There is no
  [GPU pointer][c-gpuptr], no heap, no placement and no aliasing; the backend suballocates. The Vulkan backend owns a
  block allocator (16 MiB blocks for allocations under 2 MiB, 64 MiB increments above) with a defragmenter
  ([`SDL_gpu_vulkan.c`][vk-defines]).
- **GPU buffers are never mapped.** Only an `SDL_GPUTransferBuffer` (usage `UPLOAD` or `DOWNLOAD`) can be mapped with
  `SDL_MapGPUTransferBuffer`. Every upload is a map → write → unmap → `SDL_UploadToGPUBuffer`/`SDL_UploadToGPUTexture`
  inside a copy pass, even on UMA or ReBAR hardware where the copy is avoidable — the opposite of the
  [CPU-mapped GPU memory][c-upload] the NGA proposal builds on.
- **Readback** is `SDL_DownloadFromGPUBuffer`/`Texture` into a download transfer buffer, made safe to read by
  `SDL_SubmitGPUCommandBufferAndAcquireFence` + `SDL_WaitForGPUFences`.
- **Cycling replaces explicit lifetime tracking.** Every write entry point — transfer-buffer map, upload destination,
  color/depth target info, compute read-write binding — takes a `bool cycle`. Each `SDL_GPUBuffer`/`Texture` is a
  container of internal resources: _"When cycle is true, if the resource is bound, the cycle rotates to the next unbound
  internal resource, or if none are available, a new one is created"_ ([`SDL_gpu.h` § A Note On Cycling][h-cycle]). The
  Vulkan implementation scans the container for an internal resource with a zero reference count and creates one if none
  is free ([`VULKAN_INTERNAL_CycleActiveBuffer`][vk-cycle]). Hemsley's [cycling post][cycling] (2024-08-28) gives the
  second purpose: _"it breaks data dependencies between frames."_ The cost is stated too: _"Do not cycle when you care
  about the existing contents of a resource."_
- **Uniforms are pushed, not allocated.** `SDL_PushGPUVertexUniformData(cmd, slot, data, size)` copies into an
  internal 32 KiB uniform buffer pool (`UNIFORM_BUFFER_SIZE` in [`SDL_sysgpu.h`][sysgpu]) bound with dynamic offsets
  on Vulkan.

## Binding model

SDL GPU has the most rigid binding model in this survey: fixed slots per **stage and resource type**, mapped onto a
register/set convention the shader author must follow by hand ([binding models][c-binding]).

| Per stage (vertex, fragment, compute) | Limit | Bound with                                                  |
| ------------------------------------- | ----- | ----------------------------------------------------------- |
| Sampled texture + sampler pairs       | 16    | `SDL_BindGPU{Vertex,Fragment,Compute}Samplers`              |
| Read-only storage textures            | 8     | `SDL_BindGPU*StorageTextures`                               |
| Read-only storage buffers             | 8     | `SDL_BindGPU*StorageBuffers`                                |
| Uniform buffers                       | 4     | `SDL_PushGPU*UniformData`                                   |
| Compute read-write textures / buffers | 8 / 8 | arguments to `SDL_BeginGPUComputePass` (fixed for the pass) |
| Vertex buffers                        | 16    | `SDL_BindGPUVertexBuffers`                                  |

(Limits from [`SDL_sysgpu.h`][sysgpu].) The shader side must place resources by convention. For SPIR-V
([`SDL_CreateGPUShader` docs][h-shader]): _"For vertex shaders, use: - Set 0 for samplers, storage textures, and storage
buffers - Set 1 for uniform data"_; fragment shaders use sets 2 and 3; within a set, samplers come first, then storage
textures, then storage buffers, from binding 0 with no gaps. HLSL uses `space0`/`space1` (vertex) and `space2`/`space3`
(fragment); MSL uses argument-table indices with vertex buffers forced to `[[buffer(14)]]` onward; WGSL uses groups 0–3
with a texture/sampler interleave of its own ([same section][h-shader]). The FAQ admits the cost: _"The GPU API is very
strict with how it wants resources to be laid out and it's difficult for the API to automatically validate shaders"_
([`SDL_gpu.h` § FAQ][h-faq]). The shader creation struct therefore carries counts (`num_samplers`,
`num_storage_textures`, `num_storage_buffers`, `num_uniform_buffers`) that the application must fill, ideally from
reflection.

Underneath, each backend emulates the slots. Vulkan fetches descriptor sets from a per-command-buffer cache of pools
(`DESCRIPTOR_POOL_SIZE` 128) and binds four sets per draw with dynamic uniform offsets
([`VULKAN_INTERNAL_BindGraphicsDescriptorSets`][vk-bindsets]); D3D12 copies descriptors from CPU staging heaps into a
65,536-entry shader-visible heap ([`SDL_gpu_d3d12.c`][d3d12-heap]). No bindless, no descriptor indexing, no
[root arguments][c-root] beyond the four pushed uniform slots. Hemsley's correction during the SIGGRAPH panel sums it
up: SDL GPU does not expose descriptors; the backend manages them when bind calls are made ([panel][panel]).

## Pipelines and shaders

- **PSO contents.** `SDL_GPUGraphicsPipelineCreateInfo` bakes vertex and fragment shader, vertex input layout,
  primitive type, rasterizer, multisample, depth-stencil and blend state, and target formats — Metal/D3D12-style
  [monolithic PSOs][c-pso]. Dynamic state is limited to viewport, scissor, blend constants and stencil reference
  (`SDL_SetGPUViewport`, `SDL_SetGPUScissor`, `SDL_SetGPUBlendConstants`, `SDL_SetGPUStencilReference`; Vulkan sets
  exactly those four `VK_DYNAMIC_STATE_*` [in `VULKAN_CreateGraphicsPipeline`][vk-dyn]). Shaders are separate objects
  (`SDL_GPUShader`) reused across pipelines; compute pipelines embed their shader.
- **No pipeline cache.** The Vulkan backend passes `VK_NULL_HANDLE` as the pipeline cache ([source][vk-nocache]); there
  is no API to serialize or warm one. The [PSO explosion][c-pso] is the application's problem.
- **Shaders: per-backend formats, no SDL language.** The format bitmask is `SPIRV`, `DXBC` (SM 5.1), `DXIL` (SM 6.0),
  `MSL`, `METALLIB`, `WGSL` and `PRIVATE` ([`SDL_gpu.h`][h-formats]). The device advertises which it accepts
  (`SDL_GetGPUShaderFormats`), and the application supplies matching bytes. The rationale, from
  [Layers All The Way Down][layers]: shaders are _"content, not code"_, there is _"no material incentive for any vendor
  to create or agree upon"_ a common bytecode, and SDL's approach _"doesn't lock you into a specific workflow."_
- **SDL_shadercross** ([libsdl-org/SDL_shadercross][shadercross]) is the companion: _"It takes SPIRV or HLSL as the
  source and outputs DXBC, DXIL, SPIRV, MSL, or HLSL"_ ([README][shadercross-readme]), offline (CLI) or at runtime,
  through [SPIRV-Cross][spirv-cross], [DXC][dxc] and `d3dcompiler_47`/`vkd3d-utils`. It also reflects SPIR-V into the
  resource counts `SDL_GPUShaderCreateInfo` needs (`SDL_ShaderCross_ReflectGraphicsSPIRV`). At the surveyed revision it
  has no WGSL output, so the new WebGPU backend needs a separate SPIR-V→WGSL step (e.g. [Tint][tint] or [naga][naga]).
- **Coordinate conventions are normalized**: left-handed, D3D-style NDC with Z in `[0, 1]`, texture origin top-left;
  _"SDL will automatically convert the coordinate system behind the scenes"_ on Vulkan ([`SDL_gpu.h`][h-coord]).

## Synchronization

[Automatic tracking][c-autotrack] with a deliberately coarse, pass-granular model. There is no barrier, no image
layout, no queue and no semaphore in the API.

- **Default usage mode.** Each resource has a "default" usage derived from its usage flags (graphics-read for
  anything sampled, compute-read for compute-only resources). The Vulkan backend explains the scheme in a block comment
  ([`SDL_gpu_vulkan.c` § Memory Barriers][vk-barriers]): _"Pipeline barriers cannot be inserted during a render pass … the
  'default' usage mode of any given resource should be that it should be ready for a graphics-read operation"_; copies
  transition immediately before and after, compute bindings transition at bind time and back at `EndComputePass`, render
  targets at `BeginRenderPass`/`EndRenderPass`. Consequence: _"a texture cannot have both the SAMPLER and STORAGE_READ
  usage flags, because then it is impossible for the backend to infer which default usage mode the texture should
  use."_
- **Within a compute pass, nothing is synchronized.** _"A VERY IMPORTANT NOTE - Reads and writes in compute passes are
  NOT implicitly synchronized. … you MUST end the current compute pass and begin a new one"_
  ([`SDL_BeginGPUComputePass` docs][h-compute]). Pass boundaries are the only barrier the user can request — a
  pass-granular version of NGA's [global barrier][c-barriers].
- **CPU–GPU hazards** are handled by cycling (above), not by waits. Explicit waiting exists only as
  `SDL_WaitForGPUFences`, `SDL_QueryGPUFence` and `SDL_WaitForGPUIdle`; there are no [timeline semaphores][c-timeline].
- **One queue.** The Vulkan backend opens a single `unifiedQueue` ([source][vk-queue]); there is no async compute or
  copy queue, so there is no cross-queue sync to expose.

## Commands and submission

- Command buffers are acquired per use (`SDL_AcquireGPUCommandBuffer`), recorded and submitted once — the
  [transient command buffer][c-transient] model; backends pool the native objects. _"The command buffer may only be
  used on the thread it was acquired on"_, and several may be recorded in parallel on different threads provided they
  are submitted in order ([`SDL_gpu.h`][h-acquire]).
- Work is grouped into three pass kinds — render, compute, copy — and only one may be open at a time. Render passes take
  up to four color targets plus one depth target, each with load/store ops and a `cycle` flag;
  [render passes][c-renderpass] are therefore explicit and map well onto tilers. _"Beginning a new render pass is
  relatively expensive"_ is the first performance tip ([§ Performance considerations][h-perf]).
- Indirect work: `SDL_DrawGPUPrimitivesIndirect`, `SDL_DrawGPUIndexedPrimitivesIndirect`,
  `SDL_DispatchGPUComputeIndirect`. No multi-draw-indirect-count, no mesh shaders, no ray tracing — the FAQ files these
  as not "never" but not "near future" ([§ FAQ][h-faq]).
- Utilities a lower-level RHI would leave out: `SDL_GenerateMipmapsForGPUTexture` and `SDL_BlitGPUTexture`.

## Presentation and device lifecycle

- **Swapchain integration with SDL windows.** `SDL_ClaimWindowForGPUDevice` creates the surface and swapchain for an
  `SDL_Window`; `SDL_WaitAndAcquireGPUSwapchainTexture` (blocking) or `SDL_AcquireGPUSwapchainTexture` (may return
  `NULL`) yields a texture usable as a color target; `SDL_SubmitGPUCommandBuffer` presents. Composition
  (`SDR`, `SDR_LINEAR`, `HDR_EXTENDED_LINEAR`, `HDR10_ST2084`) and present mode (`VSYNC`, `IMMEDIATE`, `MAILBOX`) are
  queried and set per window.
- **Frame pacing** is one integer: `SDL_SetGPUAllowedFramesInFlight` (1–3, default 2) ([`SDL_gpu.h`][h-fif]).
  Out-of-date and lost surfaces are recreated internally (`VK_ERROR_SURFACE_LOST_KHR` flags a recreation on the next
  acquire, [source][vk-surfacelost]).
- **Headless** use is supported: create a device and never claim a window.
- **Device loss is not modelled.** Nothing in `SDL_gpu.h` mentions a lost device; `VK_ERROR_DEVICE_LOST` surfaces only as
  a failed call with `SDL_GetError()` text, and D3D12's `DXGI_ERROR_DEVICE_REMOVED` is logged with its removal reason
  ([`SDL_gpu_d3d12.c`][d3d12-removed]). There is no recovery protocol — contrast SDL's own 2D renderer, which has
  `SDL_EVENT_RENDER_DEVICE_LOST` ([`SDL_events.h`][events]). See [device loss][c-devloss]. The Xbox-specific
  `SDL_GDKSuspendGPU`/`SDL_GDKResumeGPU` pair is the only lifecycle hook.

## Portability and hardware floor

The floor is set by the "99% support" rule ([panel][panel]) and stated per backend ([§ System Requirements][h-sysreq]):

| Backend | Minimum                                                                                                                                                                                                                     |
| ------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Vulkan  | 1.0 + `VK_KHR_swapchain`, `VK_KHR_maintenance1`, `independentBlend`, `imageCubeArray`, `depthClamp`, `shaderClipDistance`, `drawIndirectFirstInstance`, `sampleRateShading` (four can be waived for Android via properties) |
| D3D12   | Windows 10, feature level 11_0, resource binding tier 2 (tier 1 opt-in "to support Intel Haswell and Broadwell GPUs")                                                                                                       |
| Metal   | macOS 10.14 on Apple Silicon or Mac2-family GPUs; iOS/tvOS 13 on A9+; simulators unsupported                                                                                                                                |
| WebGPU  | browser WebGPU with seven required features (`BGRA8UnormStorage`, `Depth32FloatStencil8`, `IndirectFirstInstance`, …)                                                                                                       |

- **Feature querying is deliberately thin**: texture-format support (`SDL_GPUTextureSupportsFormat`), sample counts,
  present modes and compositions; no capability tiers. The design goal is that the app "won't have to branch".
- **Software rasterizers** are first-class on Vulkan: device enumeration _"includes drivers of all types, including
  software renderers (for example, the Lavapipe Mesa driver)"_ unless
  `SDL_PROP_GPU_DEVICE_CREATE_VULKAN_REQUIRE_HARDWARE_ACCELERATION_BOOLEAN` is set ([`SDL_gpu.h`][h-lavapipe]). Dozen
  (Vulkan-on-D3D12) is detected and ranked between CPU and integrated devices.
- **Tilers** are served by explicit load/store ops and by the absence of mid-pass barriers.
- macOS is served by the Metal backend; the Vulkan backend sets a MoltenVK workaround
  (`MVK_CONFIG_FULL_IMAGE_VIEW_SWIZZLE`) at load ([source][vk-mvk]), but the header lists Vulkan only for Windows,
  Linux, Switch and Android — Vulkan-on-MoltenVK is not a documented configuration (unverified whether it works).

## Tooling and validation

- `debug_mode` at device creation turns on the native validation layer (Vulkan validation layers, D3D12 debug layer)
  **and** SDL's own checks in `SDL_gpu.c` (77 `debug_mode` guards at this revision: wrong pass type, missing usage
  flags, unbound slots). The comment in the Vulkan backend points users at sync validation:
  `VK_KHRONOS_VALIDATION_VALIDATE_SYNC=1` ([source][vk-barriers]).
- Debug names and markers: `SDL_SetGPUBufferName`, `SDL_SetGPUTextureName`, `SDL_InsertGPUDebugLabel`,
  `SDL_PushGPUDebugGroup`/`Pop`. The header's debugging section recommends RenderDoc, Xcode's Metal capture and the
  browser console for WebGPU ([§ Debugging][h-debug]).
- Error reporting is SDL's: a `false`/`NULL` return plus `SDL_GetError()`.

## Overhead

No published per-draw measurements were found for SDL GPU (searched the wiki, the moonside.games blog and the SIGGRAPH
2025 transcript). Structural costs visible in source:

- **Per-bind descriptor work.** Every draw after a binding change fetches a fresh descriptor set from a pool and writes
  it ([`VULKAN_INTERNAL_FetchDescriptorSet`][vk-fetchset]) — classic Vulkan-1.0 cost, not bindless-flat.
- **Reference counting per resource per command buffer** (`SDL_AtomicInt referenceCount`) to drive cycling and deferred
  destruction.
- **Hash tables** for Vulkan render passes and framebuffers (`RenderPassHashTableKey`, `FramebufferHashTableKey`) because
  the backend does not use dynamic rendering.
- **Conservative barriers**: transitions to and from each resource's default usage around every copy and compute pass,
  instead of minimal ones.
- Cycling trades memory for stalls: a texture cycled every frame costs up to frames-in-flight extra copies of the
  whole texture.

## API surface and ergonomics

- **Size.** 5,167 header lines of which most are documentation; 97 functions (`grep -c '^extern SDL_DECLSPEC'
include/SDL3/SDL_gpu.h`). Configuration beyond the basics goes through SDL properties
  (`SDL_CreateGPUDeviceWithProperties` with string-keyed values such as
  `SDL_PROP_GPU_DEVICE_CREATE_D3D12_ALLOW_FEWER_RESOURCE_SLOTS_BOOLEAN`), which keeps the ABI stable.
- **Handle model.** Opaque pointers to incomplete structs; release is explicit (`SDL_ReleaseGPU*`) and deferred until the
  GPU is done with the object.
- **C ABI, no vtables, no templates.** Struct-by-pointer creation infos, plain enums and bitflags.
- **From D.** Trivially bindable; [BindBC/bindbc-sdl][bindbc-sdl] already ships `source/sdl/gpu.d`, covering the GPU
  API up to SDL 3.6 configuration levels (`SDL_3_6`), loadable statically or dynamically. The whole stack (window, input,
  audio, GPU) comes as one dependency — which is also its cost for a project that already has its own windowing.

---

## Strengths

- **Smallest conceptual surface of the modern-model RHIs**: passes, pipelines, pushed uniforms and slots; no barriers,
  descriptors, layouts or queues.
- **Cycling is a clean answer to CPU-write-after-GPU-read** without fences, and the API makes the hazard visible at each
  write site instead of hiding it.
- **Exceptionally well-documented header**, including per-language binding layouts with examples and an honest
  performance FAQ.
- **Wide, conservative floor**: Vulkan 1.0, D3D12 FL 11_0, A9-era Metal, consoles via the `PRIVATE` format, lavapipe by
  default.
- **Shader-format agnosticism** means no house language to learn and no translation layer inside the runtime.
- **Production-proven** in FNA and the SDL 2D renderer's GPU driver (`src/render/gpu/`).

## Weaknesses

- **No bindless, no GPU pointers, no mapped GPU buffers**: GPU-driven rendering stops at indirect draws with fixed
  slots; every upload pays a copy pass even on UMA. Bindless is excluded on principle, not deferred.
- **Hand-maintained register/set conventions** that the runtime cannot validate; a mismatch is a silent wrong binding.
- **Usage-flag restrictions leak from the tracking design** (no `SAMPLER | GRAPHICS_STORAGE_READ` texture).
- **No device-loss model**, no pipeline cache, no async queues, no timeline semaphores.
- **Compute passes are unsynchronized internally**, so dependent dispatches must be split into separate passes.
- **Per-backend shader bytes** shift cross-compilation onto every application (or onto `SDL_shadercross`, which brings
  SPIRV-Cross and DXC as runtime dependencies if used online).

## Key design decisions and trade-offs

| Decision                                                     | Rationale                                                                | Trade-off                                                                              |
| ------------------------------------------------------------ | ------------------------------------------------------------------------ | -------------------------------------------------------------------------------------- |
| `cycle` flag on every write instead of barriers or fences    | CPU and cross-frame hazards resolved without stalls or user tracking     | Memory overhead (whole-resource copies); contents undefined after a cycle              |
| Default-usage-mode tracking, transitions at pass edges       | No per-command-buffer state records; never needs a barrier inside a pass | Conservative barriers; forbids some usage-flag combinations                            |
| Fixed per-stage slots with a set/space/register convention   | One binding model across Vulkan, D3D12, Metal and WebGPU; no descriptors | Rigid limits (16/8/8/4); unvalidated shader layout; no bindless                        |
| Per-backend shader formats, external `SDL_shadercross`       | No house language; works with existing toolchains; nothing to maintain   | Every app must produce up to four formats; online translation drags in large libraries |
| Only transfer buffers are mappable                           | Uniform upload path on every backend, discrete or UMA                    | Extra copy on UMA/ReBAR; no persistent mapping                                         |
| "99% support" extension rule, one way to do things           | App never branches on capabilities                                       | Excludes mesh shaders, ray tracing, bindless, descriptor buffers                       |
| Pushed uniforms (4 slots per stage, persistent across draws) | Cheap small-constant path without buffer management                      | Not a substitute for root pointers; large data must go through storage buffers         |

## Relevance to sparkles

- **Borrow the `cycle` idea for the 2D canvas.** `libs/ui-vulkan` re-uploads vertex and uniform data every frame; a
  per-write `cycle` flag (rotate to a free internal copy if the GPU still holds the current one) is a small, explicit
  replacement for ad-hoc per-frame ring buffers, and documents the hazard at the call site.
- **Borrow the documentation discipline**: binding conventions written per shader language, with examples, in the
  header itself.
- **Avoid the fixed register convention.** sparkles writes shaders in D and compiles them with `shader-compile`; it
  controls the reflection, so a binding model generated from the shader (or [bindless][c-bindless]) beats a
  hand-numbered set/binding contract.
- **Avoid mapping-only-through-transfer-buffers.** sparkles runs on lavapipe (UMA) and integrated GPUs where direct
  writes are free; an RHI should expose them ([upload paths][c-upload]).
- **SDL GPU as a backend option** is viable from D through `bindbc-sdl`, and it would accept sparkles' SPIR-V on Vulkan
  directly — but on macOS it would need MSL (the Metal backend), whereas sparkles today relies on MoltenVK.

## Sources

- [libsdl-org/SDL at the surveyed revision][repo]
- [`include/SDL3/SDL_gpu.h` — overview, cycling, uniform, debugging, requirements sections][h]
- [`src/gpu/vulkan/SDL_gpu_vulkan.c` — barrier strategy comment, cycling, descriptor sets][vk-barriers]
- [`src/gpu/d3d12/SDL_gpu_d3d12.c` — descriptor heaps, device removal][d3d12-heap]
- [`src/gpu/SDL_sysgpu.h` — slot limits][sysgpu]
- [`test/testgpu_simple_clear.c` — minimal frame][t-clear]
- [SDL3 wiki — CategoryGPU][wiki]
- [Evan Hemsley, "Layers All The Way Down: The Untold Story of Shader Compilation" (2024-07-01)][layers]
- [Evan Hemsley, "SDL GPU API Concepts: Data Transfer and Cycling" (2024-08-28)][cycling]
- [SIGGRAPH 2025 panel transcript, "Using the SDL GPU Graphics API in Education"][panel]
- [SDL Discourse — "SDL: Add the SDL_GPU API" commit announcement (2024-08-29)][commit]
- [Ryan C. Gordon, SDL GPU API proposal (gist)][icculus]
- [libsdl-org/SDL_shadercross][shadercross] · [MoonsideGames/Refresh][refresh] · [TheSpydog/SDL_gpu_examples][examples]
- [BindBC/bindbc-sdl — D bindings incl. `sdl/gpu.d`][bindbc-sdl]
- Related: [concepts][concepts] · [comparison][comparison] · [sokol-gfx][sokol] · [bgfx][bgfx] · [wgpu][wgpu] ·
  [NVRHI][nvrhi] · [window-system-integration: SDL3][wsi-sdl3]

<!-- References -->

[repo]: https://github.com/libsdl-org/SDL/tree/4578269dbafef4b8bad41f42297d8516e5d1b223
[h]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h
[h-overview]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L24-L155
[h-perf]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L157-L178
[h-faq]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L180-L215
[h-sysreq]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L217-L307
[h-coord]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L309-L327
[h-cycle]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L349-L393
[h-debug]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L395-L428
[h-usage]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L959-L1047
[h-formats]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L1089-L1096
[h-lavapipe]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L2409-L2416
[h-shader]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L3006-L3247
[h-acquire]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L3640-L3668
[h-compute]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L4160-L4200
[h-fif]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_gpu.h#L4714-L4738
[c-backends]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/SDL_gpu.c#L315-L337
[sysgpu]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/SDL_sysgpu.h#L31-L38
[vk-defines]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L68-L74
[vk-barriers]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L2560-L2597
[vk-cycle]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L5978-L6019
[vk-fetchset]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L5140-L5175
[vk-bindsets]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L5176-L5340
[vk-dyn]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L6378-L6384
[vk-nocache]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L6631-L6634
[vk-surfacelost]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L10230-L10236
[vk-mvk]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L12717-L12720
[vk-queue]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/vulkan/SDL_gpu_vulkan.c#L12708-L12712
[d3d12-heap]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/d3d12/SDL_gpu_d3d12.c#L129-L131
[d3d12-removed]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/src/gpu/d3d12/SDL_gpu_d3d12.c#L1290-L1300
[events]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/include/SDL3/SDL_events.h#L296-L300
[t-clear]: https://github.com/libsdl-org/SDL/blob/4578269dbafef4b8bad41f42297d8516e5d1b223/test/testgpu_simple_clear.c#L75-L115
[wiki]: https://wiki.libsdl.org/SDL3/CategoryGPU
[layers]: https://moonside.games/posts/layers-all-the-way-down/
[cycling]: https://moonside.games/posts/sdl-gpu-concepts-cycling/
[panel]: https://wiki.libsdl.org/SDL3/SIGGRAPH2025PanelTranscript
[commit]: https://discourse.libsdl.org/t/sdl-add-the-sdl-gpu-api/53845
[icculus]: https://gist.github.com/icculus/f731224bef3906e4c5e8cbed6f98bb08
[shadercross]: https://github.com/libsdl-org/SDL_shadercross/tree/44d743a8035bb1fb888ffd86c3b1ec30d4ddb2a6
[shadercross-readme]: https://github.com/libsdl-org/SDL_shadercross/blob/44d743a8035bb1fb888ffd86c3b1ec30d4ddb2a6/README.txt
[refresh]: https://github.com/MoonsideGames/Refresh/tree/1e4fff149e9d42e0d32f972b577894d624195390
[examples]: https://github.com/TheSpydog/SDL_gpu_examples/tree/c20307e1aa39990ccf338069fbe450de67c4f270
[bindbc-sdl]: https://github.com/BindBC/bindbc-sdl/blob/969c2b08a49aac58f8417ce6b168708bde2802f9/source/sdl/gpu.d
[tiers]: ./concepts.md#abstraction-tiers
[c-gpuptr]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-root]: ./concepts.md#root-arguments
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-autotrack]: ./concepts.md#automatic-state-tracking
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-renderpass]: ./concepts.md#render-passes-and-tile-based-gpus
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-devloss]: ./concepts.md#device-loss
[concepts]: ./concepts.md
[comparison]: ./comparison.md
[sokol]: ./sokol-gfx.md
[bgfx]: ./bgfx.md
[wgpu]: ./wgpu.md
[nvrhi]: ./nvrhi.md
[wsi-sdl3]: ../window-system-integration/sdl3.md
[spirv-cross]: ../shading-languages/spirv-cross.md
[dxc]: ../shading-languages/dxc.md
[tint]: ../shading-languages/tint.md
[naga]: ../shading-languages/naga.md
