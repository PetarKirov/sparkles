# WebGPU and `webgpu.h` (W3C spec / C API)

The W3C GPU API that browsers expose to untrusted pages, also shipped natively as a stable C header (`webgpu.h`) implemented by Dawn and wgpu-native: the one portable explicit-era API whose semantics are specified, conformance-tested and validated for safety, at the price of a deliberately conservative binding and memory model.

| Field             | Value                                                                                                                                                                                                         |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | Specification in Bikeshed (`spec/index.bs`, WebIDL); C ABI in `webgpu.h`; shading language WGSL                                                                                                               |
| License           | W3C Software and Document License (spec); BSD-3-Clause (`webgpu-headers`)                                                                                                                                     |
| Repository        | [gpuweb/gpuweb][gpuweb-repo] · [webgpu-native/webgpu-headers][headers-repo] · implementations [Dawn][dawn] and [gfx-rs/wgpu-native][wgpu-native-repo]                                                         |
| Documentation     | [W3C TR: WebGPU][tr] (Candidate Recommendation Draft) · [WGSL][wgsl-tr] · [`webgpu.h` docs][headers-docs]                                                                                                     |
| Key authors       | GPU for the Web Community Group / Working Group (editors from Google, Mozilla, Apple and others); `webgpu.h` co-maintained by the Dawn and wgpu teams                                                         |
| Category          | `native API` (portable) — see [abstraction tiers][c-tiers]                                                                                                                                                    |
| Backends          | Implementations map onto D3D12, Metal and Vulkan ("Core"); Compatibility mode adds D3D11 and OpenGL ES 3.1; in browsers, plus a JS binding                                                                    |
| Hardware floor    | Core: GPUs with a D3D12, Metal or Vulkan driver (the spec says "post-2014 native GPU APIs"); Compatibility: D3D11 / GLES 3.1 class (see [Portability](#portability-and-hardware-floor))                       |
| Revision surveyed | gpuweb `e868a14cc11c83fed872cbae9fefbe1b0a13560a` (2026-12-08) · webgpu-headers `a1dc77409bb2b8bd80540cbf4b8db219e123e909` (2026-09-28) · wgpu-native `418b61e84a87cfb3230f11f89ec7230b43dd6f8d` (2026-12-03) |

> [!NOTE]
> This page studies WebGPU as an **API design** (and `webgpu.h` as a native
> portability target). The implementation that sits under it in Rust — usage
> tracking, barrier derivation, overhead measurements — is in [wgpu][wgpu-page]
> and, as a Vulkan wrapper, in [`../vulkan/rust-wgpu.md`][vk-wgpu]. Its shading
> languages are covered in [WGSL][sl-wgsl], [Tint][sl-tint] and [naga][sl-naga].

---

## Overview

### What it solves

Before WebGPU, a program that wanted one GPU API across Windows, macOS/iOS, Linux and Android had to choose between OpenGL (a 1990s state machine, deprecated on Apple platforms) and writing three backends. WebGPU is the intersection of D3D12, Metal and Vulkan that can be **validated completely**: every call is checked so that a web page can never reach driver undefined behaviour, read another origin's memory, or hang the system through an API misuse. That requirement — not performance — determines nearly every design choice: immutable bind groups whose contents are known at creation, usage scopes validated per pass, implicit barriers derived by the implementation, buffers that are either mapped or usable by the GPU but never both, bounds-checked shaders, zero-initialised resources.

The same object model was then exported to native code. `webgpu.h` is described by its repository as _"the stable C header `webgpu.h`, a C API equivalent of the WebGPU API for JavaScript"_ ([README][headers-readme]); it is implemented by Dawn (Chromium's C++ implementation), by Emdawnwebgpu (which forwards to the browser from WebAssembly), and — with a lag — by wgpu-native (C bindings over [wgpu][wgpu-page]'s `wgpu-core`). A program written against `webgpu.h` therefore runs natively on all desktop and mobile platforms and, recompiled to Wasm, in a browser.

### Design philosophy

The spec's security section states the rule every other decision derives from ([`spec/sections/privacy-and-security.bs`][spec-security]):

> _"The general approach is strictly validating all the commands before they reach GPU, ensuring that a page can only work with its own data."_

and the introduction fixes the target era ([`spec/index.bs`][spec-intro]):

> _"The API is designed from the ground up to efficiently map to (post-2014) native GPU APIs."_

The `webgpu-headers` README argues the native case: _"While WebGPU is a JavaScript API made for the Web, it is a good tradeoff of ergonomic, efficient and portable graphics API"_ ([README][headers-readme]).

Three consequences:

1. **Validation is not optional and not a debug layer.** It is part of the contract ("the range of allowed WebGPU behaviors is defined for any input", [security section][spec-security]); a native implementation may offer toggles to skip it, but the API surface is shaped so that it _can_ be validated cheaply (immutable objects, coarse usage scopes).
2. **Implicit synchronization.** The application never writes a barrier. The spec defines _usage scopes_ and _compatible usage lists_; the implementation inserts the transitions ([concepts: automatic state tracking][c-auto]).
3. **Lowest common denominator, extended by features.** The core is what all three native APIs do safely; anything else (bindless, subgroups, 64-bit atomics, mesh shading) is an optional `GPUFeatureName` or a proposal, and many shipped as proposals years after 1.0.

Sebastian Aaltonen's ["No Graphics API"][nga-blog] (2025-12-16) treats WebGPU as the conservative pole of the design space: _"WebGPU design is based on 10 year old core Vulkan 1.0 with extra restrictions"_, _"WebGPU doesn't support bindless resources, 64-bit GPU pointers or persistently mapped GPU memory"_, and _"It feels like a mix between DirectX 11 and Vulkan 1.0"_ — while also crediting it: _"It is a great improvement for web graphics, but doesn't meet modern bindless API standards."_ The post promises a separate WebGPU article (not published as of 2026-12-11, as far as this survey found). Each claim is checked against the 2026 spec below; see the [NGA deep-dive][nga] for the opposite design.

---

## How it works

**Object graph.** `GPUAdapter` (a physical GPU) → `GPUDevice` (a logical device, the unit of validation, error scopes and loss) → one `GPUQueue` (`device.queue`; multi-queue is still a `POSTV1` note in the spec). Resources: `GPUBuffer`, `GPUTexture`, `GPUTextureView`, `GPUSampler`, `GPUExternalTexture`, `GPUQuerySet`. Binding: `GPUBindGroupLayout` → `GPUPipelineLayout` (up to `maxBindGroups` layouts; default limit 4) and `GPUBindGroup`. Pipelines: `GPURenderPipeline`, `GPUComputePipeline`, from a `GPUShaderModule` holding WGSL. Recording: `GPUCommandEncoder` → `GPURenderPassEncoder`/`GPUComputePassEncoder` → `GPUCommandBuffer` (single-use), plus re-playable `GPURenderBundle`s.

**Timelines.** The spec models three: the _content timeline_ (the calling thread), the _device timeline_ (the implementation's validation and object creation, possibly in another process) and the _queue timeline_ (the GPU). Errors are generated on the device timeline and reported asynchronously (error scopes, `uncapturederror`), so creation calls always return a handle — possibly an invalid one that poisons later use.

**The C header.** `webgpu.h` maps each interface to an opaque, refcounted handle (`typedef struct WGPUBufferImpl* WGPUBuffer`, [`webgpu.h` L217–L245][h-handles]), each dictionary to a struct extensible through a `nextInChain` linked list (`WGPUChainedStruct { next; sType; }`, [L1519–L1522][h-chain]), and each promise to a `WGPUFuture` plus a callback-info struct with an explicit `WGPUCallbackMode` (`WaitAnyOnly`, `AllowProcessEvents`, `AllowSpontaneous`, [L458–L479][h-cbmode]) that can be waited on with `wgpuInstanceWaitAny` ([L6431][h-waitany]).

A complete frame through `webgpu.h`, here written **in D** against the `bindbc-wgpu` binding to wgpu-native ([`demo/src/main.d` L360–L399][bindbc-demo]) — no barrier, layout, fence or semaphore appears:

```d
// bindbc-wgpu/demo/src/main.d (abridged): one frame
WGPUCommandEncoder commEncoder = wgpuDeviceCreateCommandEncoder(device, &ceDesc);
WGPURenderPassColorAttachment colorAttachment = {
    view: frame, depthSlice: WGPU_DEPTH_SLICE_UNDEFINED, resolveTarget: null,
    loadOp: WGPULoadOp.Clear, storeOp: WGPUStoreOp.Store,
    clearValue: WGPUColor(0.5, 0.5, 0.5, 1.0)
};
WGPURenderPassDescriptor passDesc = {
    colorAttachments: &colorAttachment, colorAttachmentCount: 1, depthStencilAttachment: null
};
WGPURenderPassEncoder renderPass = wgpuCommandEncoderBeginRenderPass(commEncoder, &passDesc);
wgpuRenderPassEncoderSetPipeline(renderPass, pipeline);
wgpuRenderPassEncoderSetBindGroup(renderPass, 0, bindGroup, 0, null);
wgpuRenderPassEncoderDraw(renderPass, 3, 1, 0, 0);
wgpuRenderPassEncoderEnd(renderPass);
WGPUCommandBuffer cmdBuffer = wgpuCommandEncoderFinish(commEncoder, &cmdbufDesc);
wgpuQueueSubmit(queue, 1, &cmdBuffer);
wgpuSurfacePresent(surface);
```

**Size.** `wc -l webgpu.h` on the surveyed `webgpu-headers` revision gives **6,774 lines**, of which **2,499** are neither blank nor comment lines (`grep -v '^\s*\(\*\|/\*\*\|\*/\|//\)' webgpu.h | grep -v '^\s*$' | wc -l`); it declares **202** `WGPU_EXPORT` functions, **90** structs and **54** enums. Aaltonen's figure — _"WebGPU has a smaller feature set and features a ~2700 line API (Emscripten C header)"_ — is consistent with the comment-stripped count of the stable header. wgpu-native adds `ffi/wgpu.h` (1,601 lines) of native extensions ([wgpu-native][wgpu-native-h]).

---

## Resources and memory

- **Buffers are objects, not pointers.** A `GPUBuffer` is created with a fixed `size` and `usage` bitset (`MAP_READ`, `MAP_WRITE`, `COPY_SRC`, `COPY_DST`, `INDEX`, `VERTEX`, `UNIFORM`, `STORAGE`, `INDIRECT`, `QUERY_RESOLVE`); shaders see a buffer only through a binding with an offset and size. There is no GPU virtual address anywhere in the API: a grep of the spec, WGSL spec, design notes and every proposal in the surveyed revision for `PhysicalStorageBuffer`, `buffer_device_address` or "device address" finds only the bindless proposal's description of how _implementations_ use Vulkan's descriptor-heap addresses. **No proposal for [GPU pointers][c-bda] exists in gpuweb** — Aaltonen's "no 64-bit GPU pointers" holds, and nothing is in flight to change it.
- **No user allocation.** The implementation owns memory types, heaps and suballocation; there is no heap, placement or aliasing API. The proposal for [transient attachments][p-transient] (merged) is the only memory-placement hint: a texture whose contents live only within a render pass, which tilers can keep on-chip and other GPUs may alias across passes.
- **Mapping is exclusive, not persistent.** The spec: _"A mapped `GPUBuffer` cannot be used by the GPU and must be unmapped using `unmap()` before work using it can be submitted"_ ([Buffer Mapping, `index.bs` L3765][spec-mapping]). `mapAsync` resolves only once the GPU is done with the buffer; `mappedAtCreation` gives a synchronous first mapping. A `MAP_WRITE` buffer may only additionally be `COPY_SRC` (and `MAP_READ` only `COPY_DST`), so the GPU never reads mapped memory directly. This is exactly the "persistently mapped GPU memory" Aaltonen says is missing; wgpu exposes `MAPPABLE_PRIMARY_BUFFERS` as a native-only escape.
- **Upload paths** ([concepts: upload paths][c-upload]): `queue.writeBuffer`/`writeTexture` (the implementation stages the copy — on UMA or ReBAR it may write directly, but the API cannot promise that), or a ring of `MAP_WRITE | COPY_SRC` staging buffers plus `copyBufferToBuffer`. Either way an extra copy is the portable path.
- **Zero initialisation is mandatory.** _"WebGPU conceptually initializes all the resources to zero"_ ([security section][spec-security]), including workgroup memory, with lazy clears when the implementation can prove they are unneeded.
- **Limits are small by default.** `maxBufferSize` 256 MiB, `maxStorageBufferBindingSize` 128 MiB, `maxUniformBufferBindingSize` 64 KiB (16 KiB in compatibility mode), `maxTextureDimension2D` 8192 ([limits table, `index.bs` L1613][spec-limits]); applications request higher values the adapter reports.

## Binding model

WebGPU's [binding model][c-binding] is Vulkan's descriptor-set model made immutable:

- `GPUBindGroupLayout` declares, per `binding` number, the resource type and the shader stages that see it. `GPUPipelineLayout` lists up to `maxBindGroups` layouts — **4** by default, more only if the adapter offers and the device requests it; `layout: "auto"` derives one from the shader.
- `GPUBindGroup` is **immutable**: its resources are fixed at creation, which is what lets an implementation precompute the bind group's usage list and validate a draw in near-constant time. Changing one texture means creating a new bind group.
- Per-stage limits are tight: 16 sampled textures, 16 samplers, 8 storage buffers, 12 uniform buffers per stage, 8 dynamic uniform buffers per pipeline layout ([limits][spec-limits]). Dynamic offsets (`setBindGroup(index, group, dynamicOffsets)`) are the cheap per-draw indirection.
- **Immediate data** (push constants under another name, from the merged [`immediate-data`][p-immediate] proposal) is now core: `setImmediates(rangeOffset, data, …)` on any pass or bundle encoder ([`index.bs` L11817][spec-immediates]) with `maxImmediateSize` = 64 bytes, read in WGSL as `var<immediate>`. 64 bytes is the minimum Vulkan guarantees for push constants and one 4×4 `f32` matrix — compare NGA's single 64-bit root pointer and Vulkan's 256-byte push data in `VK_EXT_descriptor_heap`.
- There are no vertex-pulling-only or pointer-root alternatives: vertex buffers (≤ 8) and an index buffer are bound with `setVertexBuffer`/`setIndexBuffer`. Aaltonen writes that _"WebGPU doesn't use hardware vertex buffers either, yet it implements the classic vertex buffer abstraction"_; that is true of some implementations, not of the API: wgpu's Metal backend compiles vertex fetch into the shader (vertex pulling), while its Vulkan backend binds real vertex buffers under robust buffer access (see [wgpu § Pipelines and shaders][wgpu-shaders]).

### Bindless: the 2026 status

Bindless ([concepts][c-bindless]) is the largest gap Aaltonen identifies, and the most active area of gpuweb work in 2026:

| Proposal                                         | Status (gpuweb `e868a14`)                  | What it adds                                                                                                                                                                               |
| ------------------------------------------------ | ------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| [`sized-binding-arrays`][p-sized]                | Draft (2024-10-25)                         | Fixed-size `binding_array<T, N>` in a bind group, indexable — explicitly "_not_ the addition of bindless"                                                                                  |
| [`bindless`][p-bindless]                         | Draft (created 2025-10-13; edited 2026-12) | `GPUResourceTable`: a sparse, heterogeneous, updatable table of up to 65,536 resources, one current per pass; WGSL `getResource<T>(i)` / `hasResource<T>(i)` under `enable resource_table` |
| [`bindless-filterability-validation`][p-bfilter] | Draft                                      | Dynamic validation of texture/sampler filterability at the point of combination, since table types carry no filterability                                                                  |
| [`texel-buffers`][p-texel]                       | Draft                                      | `texel_buffer<Format, Access>` and `GPUTexelBufferView`                                                                                                                                    |
| [`buffer-view`][p-bufview]                       | Merged                                     | Opaque `buffer_view` type for type-punning one binding into several WGSL types (not a pointer)                                                                                             |

The [proposals index][p-readme] lists `bindless` under _Draft_: "WebGPU implementations must not expose these proposed changes". Dawn prototypes it behind `enable chromium_experimental_resource_table`, whose documentation says _"No official WebGPU specification has been written yet"_ ([Dawn doc][dawn-rt]); Chrome shipped a `texture_and_sampler_let` WGSL extension in Chrome 146 (blog dated 2026-02-25) as groundwork for methods that return textures ([Chrome blog][chrome-146]). No browser exposes bindless by default as of 2026-12-11.

The design of `GPUResourceTable` shows what "bindless, but safe" costs, and is the most useful part of gpuweb for an RHI designer:

- **Per-slot usage instead of per-resource tracking.** Each table entry carries a usage (read-only, writable, none). Entries whose resource conflicts with the current usage scope are _hidden_ from shaders — "bindings in the `GPUResourceTable` that could be used for races with other bindings in the usage scope are hidden from the shaders" ([proposal L236–L241][p-bindless-api]). The implementation keeps per-slot metadata that shaders query before every access.
- **Every access is checked.** An out-of-range or wrongly typed index returns a synthesized default resource ("a value is always returned, it may be a synthesized default value"), costing a dependent metadata load; the proposal's newest note (2026-12) sketches loading descriptor and metadata in parallel to hide it ([L708–L718][p-bindless-dep]).
- **Updates race the GPU.** "Bindings cannot be overwritten before `onSubmittedWorkDone` since the last time they were visible on the queue timeline" ([L197–L204][p-bindless-constraints]); `insert` lets the browser pick a free slot to hide that.
- **The barrier problem returns.** Because the implementation cannot see which slots a shader touches, a table that contains a just-rendered shadow map forces a barrier and visibility change per producer pass ([L418–L436][p-bindless-usage]) — the same observation behind NGA's global barriers, solved here with explicit `setResourceUsage` hints instead.
- **Rejected alternatives**: "bindless bind groups" and global per-resource "pinning" (rejected because "the pinned state was global to a resource which made WebGPU application less composable", feedback from Bevy, and because queue-timeline pinning was "not implementable in wgpu") ([L737–L762][p-bindless-alt]).
- **Native mapping**: the proposal names `VK_EXT_descriptor_heap` (resource and sampler heaps bound by device address, at least 256 bytes of push data, ≥ 2^20 resources, 4,000 samplers) as "the recommended path for bindless on drivers that support the extension" ([L206–L224][p-bindless-heap]) — a newer extension than the `VK_EXT_descriptor_buffer` NGA cites, and one shaped much like NGA's descriptor-heap proposal.

## Pipelines and shaders

- **PSO contents** ([concepts][c-pso]): a `GPURenderPipeline` bakes vertex layout, primitive topology, cull/front-face, depth-stencil state (including bias), multisample state, colour target formats with blend and write masks, and the shader entry points with `constants` (WGSL `override` values, the analogue of specialization constants). Only viewport, scissor, blend constant and stencil reference are [dynamic state][c-dynamic]. There is no dynamic rendering-state extension path: PSO permutations are as explicit as in Vulkan 1.0.
- **Pipeline creation** is synchronous (`createRenderPipeline`) or asynchronous (`createRenderPipelineAsync`, returning a promise / `WGPUFuture`). There is **no pipeline-cache object** in the spec — caching is the implementation's business (Dawn keeps an on-disk blob cache in Chrome; wgpu's `PipelineCache` is native-only).
- **Shader language**: the web spec accepts only WGSL; Dawn and wgpu also accept SPIR-V natively as an extension. Implementations translate WGSL to SPIR-V, HLSL/DXIL, MSL or GLSL with [Tint][sl-tint] (Dawn) or [naga][sl-naga] (wgpu) — [shader cross-compilation][c-xc] is built into every implementation, not a build step.
- **Shader-side safety**: WGSL has no pointers into buffers beyond function-local `ptr` to variables, no aliasing of writable bindings, and a uniformity analysis that rejects derivatives and barriers in non-uniform control flow. Out-of-bounds accesses are clamped or discarded: "the WebGPU implementation may enable a special mode (called 'robust buffer access') in the driver … Alternatively, an implementation may transform the shader code by inserting manual bounds checks" ([security section][spec-security]). Aaltonen: _"The WebGPU shader compiler (Tint or Naga) emits an extra clamp instruction for each buffer access"_.
- **Reflection**: `getBindGroupLayout(i)` on an `"auto"`-layout pipeline and `GPUShaderModule.getCompilationInfo()`; no general reflection API.
- **Optional shader features in the 2026 core spec** ([`GPUFeatureName`, `index.bs` L1550][spec-features]): `shader-f16`, `subgroups` (merged; needs Vulkan 1.1 / SPIR-V 1.3 on Vulkan, [proposal][p-subgroups]), `subgroup-size-control`, `primitive-index`, `clip-distances`, `dual-source-blending`, `atomic-vec2u-min-max`, `texture-component-swizzle`. Absent: mesh/task shaders, ray tracing, 64-bit integers, cooperative matrices (a [`subgroup-matrix`][p-sgmatrix] draft exists).

## Synchronization

WebGPU has no barrier API; this is [automatic state tracking][c-auto] by specification:

- **Usage scopes.** _"A usage scope is a map from subresource to list of internal usage"_ ([`index.bs` L1202][spec-sync]); each compute dispatch is one scope, each render pass is one scope. Within a scope, a subresource's usages must form a _compatible usage list_ — all read-only (`input`, `constant`, `storage-read`, `attachment-read`) or all `storage` — otherwise the pass is invalid ([L1103–L1146][spec-usages]). Read/write hazards inside a pass are therefore **validation errors**, not something to synchronize.
- **Between scopes** the implementation inserts whatever barriers, [layout transitions][c-layouts] and cache flushes the backend needs. The granularity is the subresource (mip × layer), so implementations track per-subresource state; how wgpu and Dawn do it is in [`../vulkan/rust-wgpu.md`][vk-wgpu-sync].
- **Storage writes within a scope are unordered.** Two dispatches in one compute pass are separate scopes, so the implementation must place a barrier between them if one writes what the other reads — WebGPU always does, even when the application knows the writes are disjoint. There is no way to say "no barrier here", which is one of the costs NGA's [global barriers][c-barriers] avoid.
- **Queues and fences.** One queue; ordering is total. CPU–GPU synchronization is `queue.onSubmittedWorkDone()` and `mapAsync`, both promises (`WGPUFuture` in C). There are no user [timeline semaphores][c-timeline] and no fence objects. (A [`TimelineFences`][d-fences] design note from the pre-1.0 era was not adopted.)
- **Render graph**: none; ordering is submission order.

## Commands and submission

- `GPUCommandEncoder` records copies, queries and passes; `finish()` yields a **single-use** `GPUCommandBuffer` — the [transient command buffer][c-transient] model Aaltonen praises: _"Metal and WebGPU feature transient command buffers, which are created just before recording"_.
- **Render passes** ([concepts][c-renderpass]) are begin/end with per-attachment `loadOp`/`storeOp` (and depth/stencil read-only flags); there are no render-pass or framebuffer objects ("Users no longer need to create persistent render pass objects, just like in Metal, DirectX 12 and WebGPU", Aaltonen). No subpasses or framebuffer fetch.
- **Render bundles** (`GPURenderBundleEncoder`) are pre-recorded, pre-validated draw sequences replayed with `executeBundles` — WebGPU's answer to per-draw validation cost and the closest thing to secondary command buffers.
- **Indirect**: `drawIndirect`, `drawIndexedIndirect`, `dispatchWorkgroupsIndirect`, one call per indirect record. Multi-draw-indirect and indirect count are not in the spec (wgpu exposes them natively as `MULTI_DRAW_INDIRECT_COUNT`). Indirect arguments are validated — implementations inject a GPU validation pass when they cannot prove draw bounds.
- **Multithreaded recording**: the JS API is single-threaded per object; `webgpu.h` implementations _may_ restrict objects to their creating thread ("implementations are allowed to require that all returned objects, except for `WGPUInstance`, can only be used from the thread they were created on", [Multithreading][h-mt]), though "native (non-Wasm) implementations **should** support multithreading". Encoders are never thread-safe.
- **Async compute/copy queues**: none.

## Presentation and device lifecycle

- **WSI**: in the browser, `GPUCanvasContext.configure` / `getCurrentTexture`. In `webgpu.h`, `WGPUSurface` is created from a chained platform descriptor (Wayland, Xlib, XCB, Metal layer, HWND, Android window, …) and configured with `wgpuSurfaceConfigure`; frames are `wgpuSurfaceGetCurrentTexture` → render → `wgpuSurfacePresent` (see the [Surfaces article][h-articles]). Present modes (`Fifo`, `Mailbox`, `Immediate`, `FifoRelaxed`) are the only frame-pacing control; there are no present timestamps or explicit latency control in the spec.
- **Device loss** ([concepts][c-devloss]) is first-class: `device.lost` is a promise (`wgpuDeviceGetLostFuture` in C) resolved with a reason (`destroyed` or `unknown`). Recovery is by creating a new adapter and device and re-uploading everything — objects cannot be migrated. Implementations deliberately lose the device on internal errors rather than expose undefined behaviour ([`index.bs` L1459][spec-lose]).
- **Headless**: a device needs no surface; compute-only and offscreen use is ordinary. Adapters can be requested with `forceFallbackAdapter` (a software adapter such as SwiftShader/WARP/lavapipe when the implementation has one).

## Portability and hardware floor

- **Core** assumes a device with D3D12, Metal or Vulkan. Implementations set their own floors beyond that; the [hardware baseline][c-baseline] is roughly "any D3D12 GPU, any Metal Apple-family GPU, Vulkan with robust buffer access". (Exact per-implementation floors — e.g. Dawn's Vulkan 1.1 requirement — are not verified here.)
- **Compatibility mode** (merged; [proposal][p-compat]) goes _down_ instead of up: `requestAdapter({ featureLevel: "compatibility" })` yields a restricted subset that runs on D3D11 and OpenGL ES 3.1. The motivation is reach: _"on Chrome on Windows, 31% of Chrome users do not have D3D11.1 or higher. On Android, 23% of Android users do not have Vulkan 1.1 (15% do not have Vulkan at all)"_ ([compat proposal L12–L14][p-compat]). It lists 24 restrictions (no cube arrays, one blend state for all attachments, no per-view mip ranges within a draw, lower limits, …). Every compatibility application is a valid core application; the `"core-features-and-limits"` feature lifts the restrictions.
- **Capability querying**: `adapter.features` (a set of `GPUFeatureName`) and `adapter.limits`; the application requests what it needs in `requestDevice` and gets exactly that — anything not requested is a validation error even if the hardware supports it, so behaviour is reproducible across machines (at the cost of fingerprinting concerns the spec discusses at length). The ["capability as a request that fails"][seam-wgpu] model is analysed in the UI-backend-seam survey.
- **Tile-based GPUs**: `loadOp`/`storeOp`, transient attachments and the absence of read-after-write within a pass all map well to tilers ([concepts][c-renderpass]); framebuffer fetch / subpass input is absent.
- **Software rasterizers**: implementations can expose a software adapter through `forceFallbackAdapter` (SwiftShader for Dawn on Vulkan; lavapipe and WARP are what wgpu's CI uses — Dawn's CI configuration is not verified here).

## Tooling and validation

- **Validation is the API**: the spec defines every error condition; the CTS ([`gpuweb/cts`][cts]) tests them. Errors arrive through `pushErrorScope`/`popErrorScope` and `uncapturederror` with human-readable messages naming the labelled objects (`label` on every descriptor).
- **Debug markers**: `pushDebugGroup`/`popDebugGroup`/`insertDebugMarker` on encoders, forwarded to RenderDoc/PIX/Xcode by native implementations. Native frame capture works (RenderDoc sees Dawn's or wgpu's Vulkan/D3D12 calls), but the capture shows the implementation's translated commands — with its injected barriers, bounds checks and clears — not the application's.
- **Timestamp queries** are a feature (`timestamp-query`), only at pass boundaries; values may be quantized for privacy in browsers.

## Overhead

- The spec mandates work native APIs leave to the developer: validation of every call, usage-scope merging per pass/dispatch, barrier derivation, zero initialisation, robust buffer access or shader bounds checks, indirect-argument validation. Measured costs for one implementation (wgpu: 5–10 % typical, ~2× worst case vs. raw `wgpu-hal`) are collected in [`../vulkan/rust-wgpu.md`][vk-wgpu-overhead]; Dawn has published no comparable figure.
- **Browser-specific** costs on top: a GPU process and IPC (Chrome's Dawn Wire serializes every call), JS→native binding overhead, and promise resolution latency for mapping. `webgpu.h` native users avoid these.
- **Per-draw**: `setBindGroup` with precomputed usage lists, `setPipeline`, `draw` — each validated. Render bundles amortize validation for static draw lists.
- Aaltonen's broader critique applies at the design level: immutable bind groups for frequently changing data, ≤ 4 sets, and copy-based uploads push engines toward many small objects and staging traffic that a pointer-plus-heap API would not need.

## API surface and ergonomics

- **Size**: 6,774 lines / 202 functions in `webgpu.h` (counted above) versus NGA's ~150-line prototype header ([NGA implementation][nga-impl]) and Vulkan's tens of thousands. The breadth is moderate; most bulk is descriptor structs and enums.
- **ABI**: plain C, opaque refcounted handles (`AddRef`/`Release`), descriptor structs with `nextInChain` extension chains, callback-info structs with futures, `WGPUStringView` (pointer + length, not NUL-terminated) for strings — well suited to a D binding. The [Ownership][h-ownership] rules are explicit: _"Applications are not required to maintain refs to WebGPU objects which are internally used by other WebGPU objects"_.
- **Extensions** follow a naming discipline (`wgpuPrefixNewFunction`, `WGPUPrefixNewEnum_NewValue`, [Extensions][h-ext]); `webgpu.yml`/`webgpu.json` are the machine-readable source from which the header is generated — directly usable to **generate D bindings** instead of hand-translating.
- **Implementation lag**: the README warns that _"wgpu-native does not yet implement the stable version of this header"_ ([README][headers-readme]); wgpu-native at `418b61e` pins its own `webgpu-headers` submodule (`673658b`) and wraps `wgpu-core` 29.0.1 while wgpu itself is at 31.0.1 ([wgpu-native `Cargo.toml`][wgpu-native-cargo]). Dawn tracks the header closely. In practice, code written for one implementation's header needs small changes for the other.
- **From D**: [`bindbc-wgpu`][bindbc] (Timur Gafarov, BSL-1.0, cloned at `~/code/repos/bindbc-wgpu`, `1edd4f5`) is a BindBC dynamic loader over wgpu-native's `libwgpu_native.so`/`.dylib`/`.dll`, with D translations of `webgpu.h` (1,537 lines) and `wgpu.h` (350 lines) and a triangle demo; its loader reports `WGPUSupport.wgpu25`, i.e. it targets wgpu-native v25-era headers ([`src/bindbc/wgpu/loader.d`][bindbc-loader]). It shows the C ABI binds cleanly from D; it also shows the maintenance cost of tracking a moving header by hand.

---

## Strengths

- **The only portable explicit-era API with a formal specification and a conformance suite**, implemented independently twice (Dawn, wgpu) and shipping in browsers — behaviour is defined for every input, not just for valid ones.
- **Safety by construction**: no driver UB reachable through the API, implicit synchronization, zero-initialised memory, bounds-checked shaders, device loss as a normal event. Suitable for untrusted content and for programs that must not crash.
- **Runs everywhere**, including D3D11/GLES 3.1 hardware through compatibility mode and the browser through Wasm, from one source.
- **A good C ABI**: opaque refcounted handles, chained descriptors, explicit futures, a machine-readable YAML/JSON description — the best-documented "bind me from another language" surface in this survey.
- **Transient command buffers and pass-local load/store** — the parts of modern API design everyone now agrees on.
- **gpuweb's bindless work is a public, reasoned record** of what making bindless safe costs: per-slot usage, default resources, update races, barrier visibility.

## Weaknesses

- **Vulkan-1.0-era binding**: immutable bind groups, 4 sets by default, 16 textures per stage by default, 64-byte immediates; bindless is still a draft in December 2026. Aaltonen's characterisation is accurate for the shipped spec.
- **No GPU pointers and none proposed**; no persistent mapping; no user memory allocation, heaps, aliasing or placement.
- **Implicit synchronization cannot be overridden**: every storage write between dispatches costs a barrier; no async compute or copy queues; no timeline semaphores.
- **No mesh shaders, ray tracing, multi-draw-indirect, 64-bit integers or pipeline caches** in the spec (native implementations add some as extensions, breaking portability).
- **Validation overhead is structural**, and robustness transforms (bounds clamps, vertex pulling on some backends) cost GPU time as well.
- **Two implementations, two header versions**: native users choose Dawn (large C++ build) or wgpu-native (Rust toolchain, lagging header).

## Key design decisions and trade-offs

| Decision                                                      | Rationale                                                                         | Trade-off                                                                                       |
| ------------------------------------------------------------- | --------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| Full validation as part of the contract                       | Untrusted web content must never reach driver UB                                  | CPU cost on every call; API shaped around what is cheap to validate                             |
| Immutable `GPUBindGroup`s, ≤ 4 per pipeline                   | Usage lists precomputed at creation; maps to every backend including tier-1 D3D12 | Churn of bind-group objects for dynamic data; no bindless without a new object type             |
| Usage scopes + implicit barriers                              | Races become validation errors; no barrier API to misuse                          | Conservative barriers (per dispatch); no user control; tracking cost in the implementation      |
| Exclusive mapping (`mapAsync`/`unmap`)                        | No CPU/GPU data race on mapped memory; works over IPC                             | Extra copies; no persistent mapping; latency on readback                                        |
| WGSL with mandatory bounds checks                             | One safe language for all backends; no pointer arithmetic                         | Translation in every implementation; clamps on every access; no pointers                        |
| Features and limits granted only when requested               | Reproducible behaviour across machines; privacy                                   | Applications must plan feature tiers; optional features fragment code paths                     |
| Compatibility mode (D3D11 / GLES 3.1) as an opt-in subset     | Reach the ~20–30 % of users without modern drivers                                | 24 extra restrictions; pulls design attention toward the floor rather than the ceiling          |
| Bindless as a separate `GPUResourceTable` with per-slot usage | Keeps race freedom without global per-resource pinning; maps to descriptor heaps  | Default-resource fallback and metadata loads on every access; explicit usage hints for barriers |
| C header generated from `webgpu.yml`                          | One machine-readable source for header, docs and other-language bindings          | Implementations lag the stable header; extensions per implementation                            |

## Relevance to sparkles

- **Borrow the C-ABI conventions** for any sparkles RHI that must be callable from outside D: opaque handles, chained descriptors (`nextInChain`/`sType`), explicit future-plus-callback-mode for asynchronous operations, and generation of the binding from a YAML/JSON description (sparkles already generates from schemas elsewhere).
- **Borrow transient command buffers and pass-scoped load/store** — they suit both desktop and tilers (Android) and agree with NGA.
- **Borrow the request-what-you-need capability model** for reproducibility in tests (lavapipe in CI vs. real GPUs): a device created with an explicit feature set behaves the same on every machine.
- **Avoid the binding model and exclusive mapping** for the native path: `libs/ui-vulkan` already wants ReBAR/UMA-direct writes and many textures (glyph atlases, images), which WebGPU's 16-texture, immutable-bind-group, copy-upload model makes awkward. The `GPUResourceTable` proposal is the useful reference for _safe_ bindless if sparkles ever needs an untrusted or validated mode.
- **`webgpu.h` as a backend target, not a model**: a `sparkles:ui` backend over `webgpu.h` (via `bindbc-wgpu` or a generated binding) would buy Wasm/browser reach; it would sit at the "tracked" tier, beneath a sparkles RHI rather than as its design template. See [comparison][comparison] and [sparkles baseline][baseline].

## Sources

- [gpuweb/gpuweb repository][gpuweb-repo] and [W3C TR: WebGPU][tr] · [WGSL][wgsl-tr]
- [`spec/index.bs` — introduction][spec-intro] · [resource usages][spec-usages] · [usage scopes][spec-sync] · [features][spec-features] · [limits][spec-limits] · [losing the device][spec-lose] · [buffer mapping][spec-mapping] · [immediate data][spec-immediates]
- [`spec/sections/privacy-and-security.bs` — security considerations][spec-security]
- [Proposals index (status lists)][p-readme] · [bindless][p-bindless] · [bindless filterability][p-bfilter] · [sized binding arrays][p-sized] · [texel buffers][p-texel] · [buffer view][p-bufview] · [compatibility mode][p-compat] · [immediate data][p-immediate] · [subgroups][p-subgroups] · [subgroup matrix][p-sgmatrix] · [transient attachments][p-transient]
- [`design/TimelineFences.md`][d-fences]
- [webgpu-native/webgpu-headers — README][headers-readme] · [`webgpu.h`][h-file] · [Multithreading][h-mt] · [Ownership][h-ownership] · [Extensions][h-ext] · [documentation site][headers-docs]
- [gfx-rs/wgpu-native][wgpu-native-repo] · [`ffi/wgpu.h`][wgpu-native-h] · [`Cargo.toml`][wgpu-native-cargo]
- [Dawn][dawn] · [Dawn: `chromium_experimental_resource_table`][dawn-rt] · [Chrome: New in WebGPU 146][chrome-146]
- [DLangGamedev/bindbc-wgpu][bindbc] · [`demo/src/main.d`][bindbc-demo] · [`src/bindbc/wgpu/loader.d`][bindbc-loader]
- [WebGPU CTS][cts]
- Sebastian Aaltonen, ["No Graphics API"][nga-blog] (2025-12-16)
- Related: [wgpu][wgpu-page] · [`../vulkan/rust-wgpu.md`][vk-wgpu] · [`../ui-backend-seam/wgpu.md`][seam-wgpu] · [No Graphics API][nga] · [concepts][concepts] · [index][index]

<!-- References -->

[gpuweb-repo]: https://github.com/gpuweb/gpuweb/tree/e868a14cc11c83fed872cbae9fefbe1b0a13560a
[tr]: https://www.w3.org/TR/webgpu/
[wgsl-tr]: https://www.w3.org/TR/WGSL/
[cts]: https://github.com/gpuweb/cts/tree/5fc72b9cba4d48d844644dc275affadae97ab1ce
[spec-intro]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L548-L577
[spec-usages]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L1103-L1146
[spec-sync]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L1198-L1240
[spec-features]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L1540-L1576
[spec-limits]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L1613-L1900
[spec-lose]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L1440-L1470
[spec-mapping]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L3765-L3790
[spec-immediates]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L11817-L11835
[spec-security]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/sections/privacy-and-security.bs#L5-L76
[p-readme]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/README.md#L33-L91
[p-bindless]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md
[p-bindless-api]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md#L234-L262
[p-bindless-constraints]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md#L197-L204
[p-bindless-heap]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md#L206-L224
[p-bindless-usage]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md#L418-L436
[p-bindless-dep]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md#L708-L718
[p-bindless-alt]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md#L737-L762
[p-bfilter]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless-filterability-validation.md
[p-sized]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/sized-binding-arrays.md
[p-texel]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/texel-buffers.md
[p-bufview]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/buffer-view.md
[p-compat]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/compatibility-mode.md#L12-L24
[p-immediate]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/immediate-data.md
[p-subgroups]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/subgroups.md
[p-sgmatrix]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/subgroup-matrix.md
[p-transient]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/transient-attachments.md
[d-fences]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/design/TimelineFences.md
[headers-repo]: https://github.com/webgpu-native/webgpu-headers/tree/a1dc77409bb2b8bd80540cbf4b8db219e123e909
[headers-readme]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/README.md
[headers-docs]: https://webgpu-native.github.io/webgpu-headers/
[h-file]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/webgpu.h
[h-handles]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/webgpu.h#L217-L245
[h-chain]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/webgpu.h#L1519-L1522
[h-cbmode]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/webgpu.h#L458-L479
[h-waitany]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/webgpu.h#L6431
[h-mt]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/doc/articles/Multithreading.md
[h-ownership]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/doc/articles/Ownership.md
[h-ext]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/doc/articles/Extensions.md
[h-articles]: https://github.com/webgpu-native/webgpu-headers/blob/a1dc77409bb2b8bd80540cbf4b8db219e123e909/doc/articles/Surfaces.md
[wgpu-native-repo]: https://github.com/gfx-rs/wgpu-native/tree/418b61e84a87cfb3230f11f89ec7230b43dd6f8d
[wgpu-native-h]: https://github.com/gfx-rs/wgpu-native/blob/418b61e84a87cfb3230f11f89ec7230b43dd6f8d/ffi/wgpu.h
[wgpu-native-cargo]: https://github.com/gfx-rs/wgpu-native/blob/418b61e84a87cfb3230f11f89ec7230b43dd6f8d/Cargo.toml#L24-L40
[dawn]: https://dawn.googlesource.com/dawn
[dawn-rt]: https://dawn.googlesource.com/dawn/+/main/docs/tint/extensions/chromium_experimental_resource_table.md
[chrome-146]: https://developer.chrome.com/blog/new-in-webgpu-146
[bindbc]: https://github.com/DLangGamedev/bindbc-wgpu/tree/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44
[bindbc-demo]: https://github.com/DLangGamedev/bindbc-wgpu/blob/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44/demo/src/main.d#L360-L399
[bindbc-loader]: https://github.com/DLangGamedev/bindbc-wgpu/blob/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44/src/bindbc/wgpu/loader.d#L101-L128
[nga-blog]: https://sebastianaaltonen.com/blog/no-graphics-api/
[nga]: ./no-graphics-api/index.md
[nga-impl]: ./no-graphics-api/implementation.md
[wgpu-page]: ./wgpu.md
[wgpu-shaders]: ./wgpu.md#pipelines-and-shaders
[comparison]: ./comparison.md
[baseline]: ./sparkles-baseline.md
[index]: ./index.md
[concepts]: ./concepts.md
[c-tiers]: ./concepts.md#abstraction-tiers
[c-bda]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-dynamic]: ./concepts.md#dynamic-state
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ./concepts.md#image-layouts
[c-auto]: ./concepts.md#automatic-state-tracking
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-renderpass]: ./concepts.md#render-passes-and-tile-based-gpus
[c-xc]: ./concepts.md#shader-cross-compilation
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-devloss]: ./concepts.md#device-loss
[c-baseline]: ./concepts.md#hardware-baseline
[vk-wgpu]: ../vulkan/rust-wgpu.md
[vk-wgpu-sync]: ../vulkan/rust-wgpu.md#synchronization-safety
[vk-wgpu-overhead]: ../vulkan/rust-wgpu.md#overhead--escape-hatches
[seam-wgpu]: ../ui-backend-seam/wgpu.md
[sl-wgsl]: ../shading-languages/wgsl.md
[sl-tint]: ../shading-languages/tint.md
[sl-naga]: ../shading-languages/naga.md
