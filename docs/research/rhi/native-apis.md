# Where the native APIs are heading (2023–2026)

How far Vulkan, Direct3D 12, Metal 4 and WebGPU have already moved toward what "[No Graphics API](./no-graphics-api/)" (NGA) asks for — GPU pointers, one global descriptor heap, stage-only barriers, no image layouts, transient command buffers, small pipeline objects — measured feature by feature, with ratification dates, driver support and device coverage.

| Field             | Value                                                                                                                                                                                                                                                                                                                   |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C (Vulkan); C++/COM (D3D12); Objective-C/Swift, with a C++ wrapper (Metal); WebIDL, plus C `webgpu.h` natively (WebGPU)                                                                                                                                                                                                 |
| License           | Vulkan specification and registry: CC-BY-4.0 / Apache-2.0 ([Vulkan-Docs][vkdocs]); D3D12 and Metal: proprietary SDKs; WebGPU: W3C Software and Document License                                                                                                                                                         |
| Repository        | [KhronosGroup/Vulkan-Docs][vkdocs] · [gpuweb/gpuweb][gpuweb] · D3D12 [DirectX-Specs][dxspecs] · Metal: none public                                                                                                                                                                                                      |
| Documentation     | [Vulkan proposals][vk-proposals] · [DirectX Developer Blog][dxblog] · [Metal developer documentation][mtl-docs] · [WebGPU specification][webgpu-tr]                                                                                                                                                                     |
| Key authors       | Khronos Vulkan Working Group; Microsoft DirectX team; Apple GPU software; W3C GPU for the Web WG                                                                                                                                                                                                                        |
| Category          | `native API` (four of them), compared against a `native-API proposal`                                                                                                                                                                                                                                                   |
| Backends          | not applicable: these are the backends every other subject of the catalog targets                                                                                                                                                                                                                                       |
| Hardware floor    | per feature — see [Portability and hardware floor](#portability-and-hardware-floor)                                                                                                                                                                                                                                     |
| Revision surveyed | Vulkan-Docs `a8b088a3fae12c8575407ea90c7c09bd653db923` (2026-10-23, spec 1.4.366); gpuweb `e868a14cc11c83fed872cbae9fefbe1b0a13560a` (2026-12-08); Mesa `docs/features.txt` at `47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5`; D3D12 Agility SDK 1.621 (2026-12-02); Metal 4 (macOS/iOS 26); gpuinfo.org fetched 2026-12-11 |

> [!NOTE]
> This is a thematic page, not a single-project deep-dive, so the skeleton is adapted: the
> metadata table is kept; `How it works` becomes a per-API account of what changed
> (with a dated timeline); the fixed spine is kept but each dimension compares the four
> APIs side by side; and the centrepiece is the
> [NGA ↔ native API mapping](#nga-proposal-native-api-mapping), followed by the
> [evidence against NGA's hardware claims](#where-the-evidence-disagrees-with-nga).

---

## Overview

### What it solves

NGA's thesis is that Vulkan, D3D12 and Metal were designed around GPUs of 2013 and carry retained-mode objects modern hardware no longer needs (see the [blog summary](./no-graphics-api/)). This page asks the empirical question behind it: **between 2023 and 2026, did the native APIs move in that direction on their own, and how much of the proposal is already shippable?** The short answer is that each API now has most of the pieces — Vulkan as optional extensions with patchy coverage, D3D12 as Agility SDK features gated by tiers, Metal 4 as a clean break that requires Apple7-class hardware and OS 26 — and none of them has all of them.

### Design philosophy

The working groups now say in their own words what NGA says. Khronos, introducing `VK_EXT_descriptor_heap` ([Khronos blog, 2026-02-05][kh-simplifying]):

> "the first concrete attempt at totally replacing the existing descriptor set subsystem in Vulkan"

The unified-image-layouts proposal, on layouts ([`VK_KHR_unified_image_layouts.adoc`, line 12][p-unified-12]):

> "it guarantees that using the `VK_IMAGE_LAYOUT_GENERAL` layout everywhere possible is just as efficient as using the other layouts."

Microsoft, on the barrier model it replaced ([Enhanced Barriers spec][dx-eb]):

> "The legacy Resource Barrier design has been a source of endless app developer frustration since the beginning of D3D12."

Apple, on Metal 4's tracking ([WWDC25 session 254][wwdc-254]):

> "To reduce tracking overhead, Metal 4 puts you in charge of synchronizing your resources."

What none of them says is "remove the old path": every new mechanism is additive, optional, and co-exists with the one it replaces. That is the structural difference from NGA, which is a clean-sheet API.

---

## How it works: what changed, API by API

### Timeline

Dates are the first public spec update carrying the extension (Vulkan-Docs `ChangeLog.adoc`), or the announcing post.

| Date       | API    | Change                                                                                                            | Source                                      |
| ---------- | ------ | ----------------------------------------------------------------------------------------------------------------- | ------------------------------------------- |
| 2021-04-20 | D3D12  | Agility SDK model; Shader Model 6.6 dynamic resources (`ResourceDescriptorHeap[]`)                                | [dx-agility], [dx-sm66]                     |
| 2022-01-25 | Vulkan | Vulkan 1.3 (1.3.204): dynamic rendering, synchronization2, maintenance4 core                                      | Vulkan-Docs `ChangeLog.adoc`                |
| 2022-03-29 | Vulkan | `VK_EXT_graphics_pipeline_library` (1.3.210)                                                                      | [a-gpl]                                     |
| 2022-09-01 | Vulkan | `VK_EXT_mesh_shader` (1.3.226)                                                                                    | [a-mesh]                                    |
| 2022-11-17 | Vulkan | `VK_EXT_descriptor_buffer` (1.3.235)                                                                              | [a-dbuf]                                    |
| 2022-11-18 | D3D12  | Enhanced Barriers retail (Agility SDK 1.608.0)                                                                    | [dx-1608]                                   |
| 2023-03-31 | Vulkan | `VK_EXT_shader_object` (1.3.246)                                                                                  | [a-so]                                      |
| 2023-07-21 | Vulkan | `VK_EXT_host_image_copy` (1.3.258); `VK_KHR_maintenance5` 2023-07-28 (1.3.260)                                    | [a-hic], [a-m5]                             |
| 2024-03-11 | D3D12  | GPU upload heaps, work graphs 1.0 and Shader Model 6.8 retail (Agility SDK 1.613)                                 | [dx-1613], [dx-wg]                          |
| 2024-08-23 | Vulkan | `VK_KHR_pipeline_binary` (1.3.294)                                                                                | [a-pb]                                      |
| 2024-09-19 | D3D12  | Announcement: Shader Model 7 will accept SPIR-V                                                                   | [dx-spirv]                                  |
| 2024-09-26 | Vulkan | `VK_EXT_device_generated_commands` (1.3.296)                                                                      | [a-dgc]                                     |
| 2024-12-03 | Vulkan | Vulkan 1.4 (1.4.303): push descriptors, dynamic rendering local read, maintenance5/6, host image copy core        | Vulkan-Docs `ChangeLog.adoc`                |
| 2024-12-19 | WebGPU | First Candidate Recommendation snapshot                                                                           | [webgpu-history]                            |
| 2025-06-06 | Vulkan | `VK_KHR_unified_image_layouts`, `VK_KHR_maintenance9`, `VK_KHR_present_wait2` (1.4.317)                           | [a-unified], [a-m9]                         |
| 2025-06-09 | Metal  | Metal 4 announced (WWDC25): `MTL4CommandBuffer`, `MTL4ArgumentTable`, stage barriers, `MTLTensor`                 | [wwdc-205]                                  |
| 2025-08-08 | Vulkan | `VK_KHR_shader_untyped_pointers` (1.4.325)                                                                        | [a-untyped]                                 |
| 2025-10-24 | Vulkan | `VK_KHR_maintenance10` (1.4.330)                                                                                  | [a-m10]                                     |
| 2026-01-23 | Vulkan | `VK_EXT_descriptor_heap` (1.4.340) and the Roadmap 2026 milestone (1.4.341)                                       | [a-dheap], [roadmap-2026], [kh-roadmap2026] |
| 2026-02-26 | D3D12  | Shader Model 6.9 retail (Agility SDK 1.619): long vectors, SER, required int64/16-bit/wave ops                    | [dx-sm69]                                   |
| 2026-03-13 | Vulkan | `VK_KHR_device_address_commands` (1.4.346)                                                                        | [a-dac]                                     |
| 2026-10-28 | D3D12  | Agility SDK 1.620: fence barriers tier 1 retail, partial graphics programs, serialized root signatures            | [dx-1620]                                   |
| 2026-11-25 | Vulkan | KosmicKrisp (Vulkan on Metal 4) Vulkan 1.4 conformant; MoltenVK deprecated to community maintenance               | [kh-kosmickrisp]                            |
| 2026-12-02 | D3D12  | Agility SDK 1.621: Shader Model 6.10 retail (linear-algebra `Matrix`) — post not fetched, from the downloads page | [dx-agility-dl]                             |

### Vulkan

- **Render passes**: `VK_KHR_dynamic_rendering` (core 1.3) removed `VkRenderPass`/`VkFramebuffer` objects; `VK_KHR_dynamic_rendering_local_read` (core 1.4) restored the tile-local reads subpasses existed for. `VK_KHR_maintenance10` adds `vkCmdEndRendering2KHR` and input-attachment information to dynamic rendering ([appendix][a-m10]).
- **Descriptors, three generations.** `VK_EXT_descriptor_buffer` (2022) put descriptors in application-owned buffer memory but kept descriptor-set and pipeline layouts and generic buffers; in `vk.xml` it is now marked `deprecatedby="VK_EXT_descriptor_heap"` ([`vk.xml` line 26992][x-dbuf]). `VK_EXT_descriptor_heap` (2026) has exactly two heaps — "the sampler heap for samplers, and the resource heap for other resources" — bound by device address with `vkCmdBindSamplerHeapEXT`/`vkCmdBindResourceHeapEXT`, written with `vkWriteResourceDescriptorsEXT` directly from images (no image views), and replaces push constants and push descriptors with `vkCmdPushDataEXT` ([proposal, lines 63–77 and 207–240][p-dheap]). Its stated target is D3D12: heaps "intended to be used to implement Shader Model 6.6 Resource Heaps in HLSL" ([line 69][p-dheap-69]). It requires Vulkan 1.2-class BDA and `VK_KHR_shader_untyped_pointers` ([`vk.xml` line 23815][x-dheap]) and deliberately leaves "fixed hardware bindings behind" ([line 52][p-dheap-52]).
- **Pointers.** Buffer device address has been core since 1.2; `VK_KHR_device_address_commands` (2026) adds address-taking versions of the older buffer-taking commands — `vkCmdCopyMemoryKHR`, `vkCmdFillMemoryKHR`, `vkCmdUpdateMemoryKHR`, `vkCmdBindIndexBuffer3KHR`, `vkCmdBindVertexBuffers3KHR`, `vkCmdDrawIndirect2KHR`, `vkCmdDispatchIndirect2KHR` and their indexed/count variants — because applications otherwise "pass both buffer handles and device addresses around" ([proposal, line 18][p-dac]). On the shader side `VK_KHR_shader_untyped_pointers` drops SPIR-V's typed pointers, since "Physical memory is not inherently typed" ([line 40][p-untyped]). `VkBuffer` objects still exist: an address is obtained from one.
- **Layouts.** `VK_KHR_unified_image_layouts` (2025) makes `GENERAL` optimal nearly everywhere; `UNDEFINED`, `PREINITIALIZED`, `PRESENT_SRC_KHR`/`SHARED_PRESENT_KHR`, the attachment-feedback-loop layout and some video layouts keep meaning ([proposal, lines 61–90][p-unified]).
- **Pipelines.** `VK_EXT_graphics_pipeline_library` (2022) splits PSOs into four linkable parts; `VK_EXT_shader_object` (2023) removes pipelines for unlinked per-stage shaders with all state dynamic; `VK_KHR_pipeline_binary` (2024, required by Roadmap 2026) exposes driver binaries for application-side caching; `VK_KHR_maintenance5` deprecated shader modules — a `VkShaderModuleCreateInfo` may be chained straight into pipeline creation ([appendix][a-m5]).
- **Maintenance 5–11** are the clean-up stream: m5 (above, plus `vkCmdBindIndexBuffer2KHR` with a size and `VkPipelineCreateFlags2`), m6 (`*2` descriptor-binding commands with `pNext`, `VK_NULL_HANDLE` index buffers), m7/m8 (property queries, depth/colour copies, 64 more access flags), m9 ("Queue family ownership transfers are no longer required for buffers and linear images", devices with no queues), m10 (dynamic-rendering completion, sRGB resolve queries), m11 (D3D-compatibility clarifications) ([appendices][a-m9]).
- **Uploads.** `VK_EXT_host_image_copy` (core-optional in 1.4, **required** by Roadmap 2026) lets the CPU write images without staging buffers or command buffers ([appendix][a-hic]).
- **GPU-driven work.** `VK_EXT_device_generated_commands` (2024) and `VK_KHR_copy_memory_indirect` (2025).
- **Roadmap 2026** ([`Roadmap-2026.adoc`][roadmap-2026]) targets "newer mid-to-high-end devices shipping in 2026": Vulkan 1.4 plus `hostImageCopy`, `robustness2`, `pipeline_binary`, maintenance7–9, `copy_memory_indirect`, **`shader_untyped_pointers`**, `cooperative_matrix`, `present_id2`/`present_wait2`, `swapchain_maintenance1`, and 200 storage/uniform buffers per stage. It does **not** require descriptor heaps, unified image layouts, mesh shaders or shader objects.

### Direct3D 12

- **Enhanced Barriers** (retail 2022-11-18) split legacy resource states into separate sync, access and layout; "Layout transitions are only needed for textures" and buffers have none ([spec][dx-eb]). Fence barriers (signal/wait inside a command list) reached tier-1 retail in Agility SDK 1.620 (2026-10-28); cross-queue tier 2 is preview-only ([1.620 post][dx-1620]).
- **Dynamic resources** (SM 6.6, 2021): `ResourceDescriptorHeap[index]` and `SamplerDescriptorHeap[index]`, under `D3D12_RESOURCE_BINDING_TIER_3` and the `CBV_SRV_UAV_HEAP_DIRECTLY_INDEXED` root-signature flag ([spec][dx-sm66-spec]). This is NGA's 32-bit-index texture heap, shipped five years earlier — but a root signature is still required to carry the flag.
- **Root arguments** have taken GPU virtual addresses since 2015 (root CBV/SRV/UAV), but "they cannot be dynamically indexed" and typed buffers cannot use them ([docs][dx-rootdesc]). There is no HLSL pointer type; the [SPIR-V adoption][dx-spirv] for Shader Model 7 is the likely vehicle, with no shipped date found.
- **GPU upload heaps** (`D3D12_HEAP_TYPE_GPU_UPLOAD`, retail 2024-03-11) expose CPU-visible VRAM; they need `GPUUploadHeapSupported` and, on discrete GPUs, resizable BAR ([spec][dx-gpuupload]).
- **Work graphs 1.0** (2024-03-11) are GPU-scheduled producer/consumer nodes ([post][dx-wg]); mesh nodes remain preview as far as found.
- **Pipelines**: Advanced Shader Delivery ships precompiled PSO databases (2025-08-20, available on all four desktop vendors by 2026-10-21) and "partial graphics programs" reuse compiled parts across variants (1.620) ([GDC 2026 post][dx-gdc2026], [ASD availability][dx-asd]). The PSO problem is attacked by distribution and reuse, not by shrinking the PSO.
- Shader Model 6.9 (retail 2026-02-26) made 64-bit integers, 16-bit types and wave ops **required** ([post][dx-sm69]); 6.10 adds `linalg::Matrix`.
- Not found: any "DirectX 12 Ultimate 2", descriptor-heap redesign, or removal of root signatures as of 2026-12-11.

### Metal 4

Announced at WWDC25 (2025-06-09), shipping in macOS/iOS 26, on "devices equipped with the Apple M1 and later, as well as the A14 Bionic and later" ([session 205][wwdc-205]):

- **Command buffers** are decoupled from queues and their memory comes from an explicit `MTL4CommandAllocator` — the [transient command buffer][c-transient] model.
- **Binding** is through `MTL4ArgumentTable`, which stores GPU addresses and resource IDs: `[argTable setAddress:buffer1.gpuAddress atIndex:0]` ([session 254][wwdc-254]). `gpuAddress` and `gpuResourceID` date from Metal 3 (macOS 13, 2022); argument buffers have been bindless since Metal 2/3.
- **Residency** is explicit through `MTLResidencySet` (macOS 15/iOS 18, 2024): "your app uses residency sets to specify the resources that Metal should make resident".
- **Synchronization**: "In Metal 4, the framework considers all resources untracked" ([article][mtl4-core]); barriers are stage-to-stage — consumer (`barrierAfterQueueStages:beforeStages:visibilityOptions:`), producer and intra-encoder forms — with no per-resource argument and no image layouts ([`MTL4CommandEncoder`][mtl4-encoder]).
- **Pipelines**: a device-independent `MTL4Compiler`, and "flexible render pipeline states" that "build common Metal IR once".
- **Also**: `MTLTensor` for machine learning in every context, placement sparse buffers and textures.

### WebGPU

WebGPU went from First Public Working Draft (2021-05-18) to Candidate Recommendation (2024-12-19; latest draft 2026-11-16) ([history][webgpu-history]) and ships in Chrome/Edge 113 (May 2023), Firefox 141 on Windows (2025-07-22) and Safari 26 ([web.dev][webdev-webgpu]). Its model is the opposite end of this page: bind groups with layouts ([`index.bs`, `GPUBindGroupLayout`][gpuweb-bgl]), no pointers, no persistent mapping, automatic barriers and layouts. Bindless, subgroups, UMA buffer mapping and multi-draw indirect are on the post-1.0 roadmap ([Chrome, 2024-11-21][chrome-next]); none of the binding proposals has shipped as of 2026-12-11 (texture/sampler "lets" are an intent-to-ship stepping stone). See [WebGPU](./webgpu.md).

---

## NGA proposal ↔ native API mapping

| NGA proposal                                                             | Vulkan (2026)                                                                                                                                         | D3D12 (2026)                                                                 | Metal 4                                                                         | WebGPU                                |
| ------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------- | ------------------------------------------------------------------------------- | ------------------------------------- |
| `gpuMalloc` returning a CPU-mapped GPU pointer (ReBAR/UMA)               | BDA (core 1.2) + `HOST_VISIBLE \| DEVICE_LOCAL` memory types; still a `VkBuffer` per address                                                          | GPU upload heaps (2024), ReBAR required on discrete; resources still objects | `MTLBuffer.gpuAddress` (2022); shared storage on UMA                            | no                                    |
| 64-bit pointer as the only root argument                                 | `vkCmdPushDataEXT` blob (≥256 bytes) holding addresses — descriptor heap (2026); before it, push constants + BDA                                      | root CBV/SRV/UAV GPU VAs, not indexable, root signature required             | argument table slots take `gpuAddress`                                          | no                                    |
| Pointers in shaders (`const Data*`)                                      | GLSL `buffer_reference`, SPIR-V `PhysicalStorageBuffer`; untyped pointers (2025, Roadmap 2026)                                                        | no HLSL pointers; SM 7 via SPIR-V announced, unshipped                       | MSL pointers (`device T*`) since Metal 1                                        | no                                    |
| Global texture heap indexed by 32-bit index                              | descriptor heap resource heap (2026); `descriptor_indexing` arrays (1.2)                                                                              | `ResourceDescriptorHeap[i]` (SM 6.6, 2021)                                   | argument buffers of `MTLResourceID`s; NGA criticises 8-byte handles per texture | proposal only                         |
| No image views                                                           | heap descriptors written directly from images (2026)                                                                                                  | views are descriptors (no view objects)                                      | texture views remain objects                                                    | views are objects                     |
| No descriptor-set / root-signature / bind-group layouts                  | pipeline layout `NULL` with descriptor heap                                                                                                           | root signature still required                                                | no layouts (argument tables)                                                    | bind group layouts required           |
| Barriers: stage masks + hazard flags, no resource lists                  | global `VkMemoryBarrier2` always legal; with unified layouts image barriers are optional "but … still required for best performance on some hardware" | Enhanced Barriers: global barriers legal, textures keep layouts              | stage-to-stage barriers, no resources                                           | automatic                             |
| No image layouts                                                         | `VK_KHR_unified_image_layouts` (2025): `GENERAL` everywhere, `UNDEFINED`/`PRESENT_SRC` kept                                                           | layouts kept for textures                                                    | none (never had them)                                                           | hidden                                |
| Split barriers on GPU-memory counters (`gpuSignalAfter`/`gpuWaitBefore`) | events (`vkCmdSetEvent2`); no memory-counter waits                                                                                                    | fence barriers inside command lists (tier 1 retail 2026)                     | `MTLFence`/events                                                               | no                                    |
| CPU sync by timeline semaphore                                           | timeline semaphores (core 1.2)                                                                                                                        | `ID3D12Fence` (always a 64-bit timeline)                                     | `MTLSharedEvent`                                                                | `onSubmittedWorkDone` promise         |
| Transient command buffers, no pools                                      | command pools still required                                                                                                                          | allocators still required                                                    | `MTL4CommandAllocator` + reusable command buffers                               | one-shot encoders (already transient) |
| Minimal PSO, separate depth-stencil/blend state                          | shader objects (2023) or GPL (2022); extended dynamic state 1–3                                                                                       | full PSO; partial graphics programs and ASD databases (2025–26)              | flexible render pipeline states (2025)                                          | full pipeline objects                 |
| No vertex buffers; index buffer stays                                    | vertex pulling via BDA always possible; vertex input still core                                                                                       | same                                                                         | same                                                                            | vertex buffers                        |
| Mesh + pixel as the modern raster path                                   | `VK_EXT_mesh_shader` (2022), 19.7% device coverage                                                                                                    | mesh shaders (DX12 Ultimate, 2020)                                           | mesh shaders (Metal 3, 2022)                                                    | no                                    |
| Indirect draws with per-draw root data via stride                        | DGC (2024), `drawIndirect2` with addresses (2026)                                                                                                     | `ExecuteIndirect`; work graphs (2024)                                        | indirect command buffers                                                        | `drawIndirect` only                   |
| Render passes kept, no barriers in begin/end                             | dynamic rendering (1.3)                                                                                                                               | `BeginRenderPass` (optional)                                                 | render encoders                                                                 | render pass encoders                  |
| Retained objects removed overall                                         | additive: every old path remains                                                                                                                      | additive                                                                     | a new `MTL4` API family beside Metal 3                                          | the most retained of the four         |

---

## Resources and memory

- **Vulkan** still creates `VkBuffer`/`VkImage` first and binds memory second — the "design flaw" NGA names — but every buffer can yield a device address, and with `device_address_commands` most commands no longer need the handle. Memory types with `DEVICE_LOCAL | HOST_VISIBLE` are the ReBAR path; host image copy is the UMA path for images.
- **D3D12** has placed resources in heaps since 2015 and GPU upload heaps since 2024; **Metal** has placement heaps (Metal 2) and placement sparse resources (Metal 4).
- **WebGPU** has neither pointers nor persistent mapping; `mapAsync` is the only CPU access.

## Binding model

Three converging designs and one holdout: Vulkan's descriptor heap and D3D12's SM 6.6 heaps are both "two heaps (samplers, resources), indexed from shaders, bound once"; Metal 4's argument tables hold addresses and resource IDs; WebGPU keeps [bind groups][c-binding]. The descriptor-heap proposal warns of "a high synchronization cost for binding a new heap on some implementations" and advises one heap for the application's lifetime ([line 240][p-dheap-240]) — the same "global heap" discipline NGA prescribes. See [bindless and descriptor heaps][c-bindless].

## Pipelines and shaders

Vulkan offers three answers to the [PSO explosion][c-pso] (library linking, shader objects, binaries); D3D12 offers distribution (Advanced Shader Delivery) and partial programs; Metal 4 offers flexible pipeline states. Shader IR is converging on SPIR-V: D3D12 announced SPIR-V for Shader Model 7 ([2024-09-19][dx-spirv]), and Vulkan's untyped pointers make SPIR-V closer to LLVM IR, which matters for any compiler — including LDC's dcompute — that starts from LLVM.

## Synchronization

All three explicit APIs now allow global, stage-only barriers. Only Metal 4 has no per-resource state at all; Vulkan with unified layouts and D3D12 Enhanced Barriers keep per-texture layouts or per-image barriers as an optimisation. Timeline-style fences exist everywhere ([timeline semaphores][c-timeline]). NGA's split barriers on GPU-memory counters have a partial analogue only in D3D12's new fence barriers.

## Commands and submission

Metal 4 is the only native API that made command memory an explicit allocator and command buffers reusable shells; Vulkan and D3D12 keep pools/allocators. GPU-driven submission advanced on all three: DGC and `copy_memory_indirect` (Vulkan), work graphs (D3D12), indirect command buffers (Metal).

## Presentation and device lifecycle

Not NGA's subject, but Roadmap 2026 is the first milestone to require swapchain support, with `present_id2`/`present_wait2` and FIFO-latest-ready ([`Roadmap-2026.adoc`][roadmap-2026]) — the [frame-pacing](./sparkles-baseline.md#presentation-and-device-lifecycle) primitives sparkles already uses. `VK_KHR_maintenance9` allows a device with no queues (headless compute/copy tooling). Device loss is unchanged in every API: [lost means recreate](./concepts.md#device-loss).

## Portability and hardware floor

### Device coverage (gpuinfo.org)

From [vulkan.gpuinfo.org/listextensions.php][gpuinfo], default filter "recent (1 year)", fetched 2026-12-11 (2,381 devices: Windows 530, Linux 435, Android 1,477, macOS 76). Coverage counts reports, not market share, and is skewed toward enthusiasts on desktop.

| Extension                             | All    | Windows | Linux  | Android | macOS  | First seen |
| ------------------------------------- | ------ | ------- | ------ | ------- | ------ | ---------- |
| `VK_KHR_buffer_device_address`        | 91.31% | 89.25%  | 95.17% | 91.74%  | 88.16% | 2019-11-25 |
| `VK_KHR_dynamic_rendering_local_read` | 47.29% | 70.57%  | 87.82% | 28.64%  | 94.74% | 2024-01-25 |
| `VK_EXT_graphics_pipeline_library`    | 39.31% | 71.89%  | 89.89% | 19.63%  | 21.05% | 2022-03-29 |
| `VK_EXT_descriptor_buffer`            | 37.38% | 69.25%  | 83.91% | 19.23%  | 21.05% | 2022-11-17 |
| `VK_EXT_shader_object`                | 22.85% | 57.36%  | 82.07% | 0.54%   | 22.37% | 2023-03-31 |
| `VK_EXT_mesh_shader`                  | 19.66% | 49.25%  | 47.82% | 5.96%   | 22.37% | 2022-09-01 |
| `VK_KHR_shader_untyped_pointers`      | 19.28% | —       | —      | —       | —      | 2025-08-12 |
| `VK_KHR_unified_image_layouts`        | 14.91% | 31.13%  | 41.15% | 4.74%   | 42.11% | 2025-06-06 |
| `VK_EXT_descriptor_heap`              | 12.52% | 28.87%  | 39.08% | 1.96%   | 14.47% | 2026-01-23 |

The BDA figure counts the extension string, which core-1.2 devices also advertise. macOS coverage of descriptor buffer/heap is most likely KosmicKrisp, since MoltenVK lists neither (inference, not verified per report).

### Drivers

| Driver (Mesa key)        | Vulkan 1.4                          | `descriptor_buffer` | `descriptor_heap` | `unified_image_layouts` | `mesh_shader` | `shader_object` |
| ------------------------ | ----------------------------------- | ------------------- | ----------------- | ----------------------- | ------------- | --------------- |
| RADV (AMD)               | gfx8+                               | yes                 | yes               | **gfx11+ only**         | yes           | yes             |
| ANV (Intel)              | yes                                 | yes                 | yes               | **no**                  | gfx12.5+      | yes             |
| NVK (NVIDIA)             | yes                                 | yes                 | no                | yes                     | yes           | yes             |
| lavapipe (software)      | yes                                 | yes                 | yes               | yes                     | yes           | yes             |
| Turnip (Adreno)          | a7xx+                               | yes                 | no                | yes                     | no            | no              |
| PanVK (Mali)             | v10+                                | v9+                 | no                | yes                     | no            | no              |
| Honeykrisp (Asahi)       | yes                                 | no                  | no                | no                      | no            | yes             |
| KosmicKrisp (on Metal 4) | conformant 2026-09 (file lists 1.3) | —                   | —                 | yes                     | —             | —               |

Source: Mesa [`docs/features.txt`][mesa-features] (lines 498, 524, 597–704 at the pinned commit). Outside Mesa: NVIDIA drivers 610+ ship `VK_EXT_descriptor_heap` ([NVIDIA, 2026-06-25][nv-dheap]). MoltenVK 1.4.2 (2026-07-24) is a layered Vulkan 1.4 with BDA but without descriptor buffer/heap, mesh or shader objects, and Khronos has moved it to community best-effort maintenance in favour of KosmicKrisp, which needs macOS 26 on Apple silicon ([Khronos, 2026-11-25][kh-kosmickrisp]).

### Android

The Android Vulkan Profiles (AVP) are the effective floor: AVP 2022 is Vulkan 1.1 + `shaderInt16`, AVP 2025 adds the memory model and external memory fd; Google reports AVP 2022 on 86.5% and AVP 2025 on 80.1% of active devices (October 2025 data, from the [profile guide][android-avp]; figures taken from search summary, not re-fetched). Android coverage of every NGA-relevant extension except BDA is below 30%, and of descriptor heap 1.96%. Sparkles' own reference phone — an Adreno 660, newer than NGA's Adreno 650 minimum — ships Vulkan 1.1.128 without dynamic rendering or synchronization2 ([sparkles baseline](./sparkles-baseline.md#portability-and-hardware-floor)).

### Software rasterizers

Lavapipe implements every extension in the driver table, which makes it a viable CI target for an NGA-shaped Vulkan backend. SwiftShader (the Android emulator's Vulkan) was not checked for descriptor heap or unified layouts; WARP's support for SM 6.6 dynamic resources was not checked.

## Tooling and validation

Each new mechanism ships with its tooling contract: descriptor heap has capture/replay sections for samplers, device addresses, images and tensors ([proposal, lines 772–838][p-dheap]); BDA capture/replay needs opaque capture addresses — the fixed-VA problem NGA raises under "Tooling". D3D12 added DirectX dump files (1.620). Metal's validation layer, per one third-party engine's README, leaks memory over a run (see [Niobium](./d-landscape.md#niobium)).

## Overhead

No vendor publishes per-call numbers for these features. The qualitative claims are: descriptor heap "a simpler alternative to descriptor sets" (NVIDIA); Metal 4 "encoders don't require memory for storing the binding tables for every resource type, at every stage" ([article][mtl4-core]); Enhanced Barriers allow fewer, coarser barriers. NGA's own throughput claims (raw loads "up to 2x" faster than texel buffers) are not native-API data.

## API surface and ergonomics

The direction is "more API, not less": Vulkan 1.4.366's registry keeps every superseded path, so `vulkan_core.h` grows with each mechanism that NGA would delete. The practical consequence for a D binding is that ImportC over the real headers (sparkles' route, [`sparkles:vulkan`](./sparkles-baseline.md#api-surface-and-ergonomics)) gets each new extension for free, while hand-written bindings fall behind (see [D landscape](./d-landscape.md)).

---

## Where the evidence disagrees with NGA

- **"Layout transitions are no longer needed" is not true on all of NGA's own minimum hardware.** Mesa enables `VK_KHR_unified_image_layouts` on RADV only for gfx11+ (RDNA3), not RDNA2, and not at all on ANV (Intel), at the pinned `features.txt` ([line 605][mesa-features]); the proposal itself says "some hardware architectures need to be modified to accommodate for this extension" ([line 45][p-unified-45]). NGA lists RDNA2 and Intel Alchemist as minimum hardware.
- **"Hardware doesn't care about individual resources" is contradicted by the proposal's own guidance:** image barriers "are still required for best performance on some hardware, even if both src and dst layouts are `VK_IMAGE_LAYOUT_GENERAL`" ([line 63][p-unified-63]).
- **Heap switches are not free.** The descriptor-heap proposal warns of "a high synchronization cost for binding a new heap on some implementations" ([line 240][p-dheap-240]); NGA's `gpuSetActiveTextureHeapPtr` per command buffer would hit it.
- **Hardware floor vs driver floor.** NGA's minimum list is hardware generations; on Android the binding constraint is the shipped driver: 1.96% descriptor-heap and 4.74% unified-layouts coverage, and an Adreno 660 stuck on Vulkan 1.1. Mesa's Turnip and PanVK — open drivers on NGA-minimum hardware — implement neither descriptor heap nor mesh shaders.
- **Supporting claim:** the working groups did converge on NGA's direction (two heaps, pointers everywhere, untyped SPIR-V, stage barriers), so the critique is about timing and coverage, not about the destination.

## Strengths

- Every NGA mechanism except memory-counter split barriers and pool-free command buffers exists in at least one shipping native API.
- Vulkan's 2026 trio (descriptor heap, device-address commands, untyped pointers) plus unified layouts is close to NGA's binding and sync model on supporting desktop drivers.
- D3D12 has had the global heap since 2021 and CPU-visible VRAM since 2024; Metal 4 has stage-only barriers and no layouts at all.
- Lavapipe implements all of it, so CI can exercise the modern path.

## Weaknesses

- Everything is optional and additive; a portable engine must still carry the old path for most Android devices and older desktop drivers.
- Coverage of the newest pieces is low: descriptor heap 12.5% of recent reports, unified layouts 14.9%.
- Metal 4 requires OS 26; MoltenVK, the established Vulkan-on-Apple route, is deprecated, and its successor requires macOS 26 on Apple silicon.
- D3D12 still has no shader pointers and still requires root signatures.
- WebGPU remains a Vulkan-1.0-era binding model with no shipped bindless.

## Key design decisions and trade-offs

| Decision                                                      | Rationale                                                                           | Trade-off                                                                      |
| ------------------------------------------------------------- | ----------------------------------------------------------------------------------- | ------------------------------------------------------------------------------ |
| Vulkan replaces descriptor buffer with descriptor heap (2026) | descriptor buffer's generic buffers had poor performance portability across vendors | a third descriptor system; deprecation of a 2022 extension engines had adopted |
| Vulkan keeps `VkBuffer` but adds address-taking commands      | backward compatibility; addresses already flow through newer extensions             | two ways to name memory in every command                                       |
| Unified layouts as a feature bit, not a removal               | some hardware still distinguishes layouts                                           | engines keep layout tracking for hardware without the bit                      |
| D3D12 keeps root signatures, adds heap indexing               | compatibility with a decade of PSO/root-signature tooling                           | NGA's "no layouts" is not reachable                                            |
| Metal 4 is a parallel API family (`MTL4*`)                    | a clean break without breaking Metal 3 apps                                         | OS 26 and Apple7+ only; two Metal APIs to support                              |
| WebGPU keeps bind groups and automatic barriers               | safety and portability on the web, including old Android GPUs                       | the furthest from NGA; bindless is post-1.0                                    |

## Relevance to sparkles

- **Vulkan remains the single sparkles backend that reaches every target**, and the modern path is reachable through it incrementally: BDA now, descriptor heap and unified layouts where offered, with the Vulkan 1.1 path kept for the reference phone. An NGA-style RHI over Vulkan must therefore have a fallback for every row of the mapping table, or drop older Android devices explicitly.
- **The shader side gates everything.** Pointers, heaps indexed from shaders and push-data blobs need `PhysicalStorageBuffer` pointers, `int64` and descriptor arrays in the dcompute fork and in `sparkles:shaders` — none of which exists today ([baseline](./sparkles-baseline.md#binding-model)). Untyped pointers (Roadmap 2026) suit an LLVM-based compiler better than typed SPIR-V pointers.
- **On macOS**, KosmicKrisp (Metal 4, macOS 26) is the path to descriptor heaps; MoltenVK, which sparkles uses today, will not get them.
- **For a 2D canvas** the wins that need no shader change are host image copy (uploads without staging on UMA and Roadmap-2026 devices), unified layouts (fewer barriers in `upload.d`), and `present_wait2`.

## Sources

- Vulkan: Vulkan-Docs at `a8b088a3…` — proposals [`VK_EXT_descriptor_heap`][p-dheap], [`VK_KHR_device_address_commands`][p-dac], [`VK_KHR_unified_image_layouts`][p-unified], [`VK_KHR_shader_untyped_pointers`][p-untyped]; appendices [`VK_EXT_descriptor_heap`][a-dheap], [`VK_EXT_descriptor_buffer`][a-dbuf], [`VK_KHR_device_address_commands`][a-dac], [`VK_KHR_unified_image_layouts`][a-unified], [`VK_KHR_shader_untyped_pointers`][a-untyped], [`VK_EXT_shader_object`][a-so], [`VK_EXT_graphics_pipeline_library`][a-gpl], [`VK_KHR_pipeline_binary`][a-pb], [`VK_KHR_maintenance5`][a-m5], [`VK_KHR_maintenance9`][a-m9], [`VK_KHR_maintenance10`][a-m10], [`VK_EXT_host_image_copy`][a-hic], [`VK_EXT_device_generated_commands`][a-dgc], [`VK_EXT_mesh_shader`][a-mesh]; [`Roadmap-2026.adoc`][roadmap-2026]; [`vk.xml`][x-dheap]; [`ChangeLog.adoc`][vk-changelog]. Khronos: [Roadmap 2026 and descriptor heap][kh-roadmap2026], [Simplifying Vulkan One Subsystem at a Time][kh-simplifying], [So Long, Image Layouts][kh-layouts], [layered Vulkan on Apple][kh-kosmickrisp]; [NVIDIA descriptor heaps][nv-dheap].
- D3D12: [Enhanced Barriers][dx-eb], [Agility SDK 1.608][dx-1608], [Agility SDK announcement][dx-agility], [SM 6.6][dx-sm66], [dynamic resources spec][dx-sm66-spec], [root descriptors][dx-rootdesc], [GPU upload heaps][dx-gpuupload], [Agility SDK 1.613][dx-1613], [work graphs][dx-wg], [SPIR-V adoption][dx-spirv], [SM 6.9][dx-sm69], [Agility SDK 1.620][dx-1620], [GDC 2026][dx-gdc2026], [Advanced Shader Delivery availability][dx-asd], [Agility SDK downloads][dx-agility-dl].
- Metal 4: [Discover Metal 4][wwdc-205], [Explore Metal 4 games][wwdc-254], [Understanding the Metal 4 core API][mtl4-core], [`MTL4CommandEncoder`][mtl4-encoder].
- WebGPU: [specification][webgpu-tr], [publication history][webgpu-history], [`index.bs`][gpuweb-bgl], [browser support][webdev-webgpu], [what's next][chrome-next].
- Coverage and drivers: [gpuinfo.org extension list][gpuinfo], [Mesa `features.txt`][mesa-features], [Android Vulkan Profiles][android-avp].

<!-- References -->

[c-binding]: ./concepts.md#binding-models
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[vkdocs]: https://github.com/KhronosGroup/Vulkan-Docs/tree/a8b088a3fae12c8575407ea90c7c09bd653db923
[gpuweb]: https://github.com/gpuweb/gpuweb/tree/e868a14cc11c83fed872cbae9fefbe1b0a13560a
[vk-proposals]: https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_descriptor_heap.html
[vk-changelog]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/ChangeLog.adoc
[p-dheap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_EXT_descriptor_heap.adoc
[p-dheap-52]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_EXT_descriptor_heap.adoc#L52
[p-dheap-69]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_EXT_descriptor_heap.adoc#L69
[p-dheap-240]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_EXT_descriptor_heap.adoc#L240
[p-dac]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_KHR_device_address_commands.adoc#L11-L18
[p-unified]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_KHR_unified_image_layouts.adoc#L61-L90
[p-unified-12]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_KHR_unified_image_layouts.adoc#L12
[p-unified-45]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_KHR_unified_image_layouts.adoc#L45
[p-unified-63]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_KHR_unified_image_layouts.adoc#L63
[p-untyped]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_KHR_shader_untyped_pointers.adoc#L40
[a-dheap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_descriptor_heap.adoc
[a-dbuf]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_descriptor_buffer.adoc
[a-dac]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_device_address_commands.adoc
[a-unified]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_unified_image_layouts.adoc
[a-untyped]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_shader_untyped_pointers.adoc
[a-so]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_shader_object.adoc
[a-gpl]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_graphics_pipeline_library.adoc
[a-pb]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_pipeline_binary.adoc
[a-m5]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_maintenance5.adoc
[a-m9]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_maintenance9.adoc
[a-m10]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_maintenance10.adoc
[a-hic]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_host_image_copy.adoc
[a-dgc]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_device_generated_commands.adoc
[a-mesh]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_mesh_shader.adoc
[roadmap-2026]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/roadmap/Roadmap-2026.adoc
[x-dheap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/xml/vk.xml#L23815
[x-dbuf]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/xml/vk.xml#L26992
[kh-roadmap2026]: https://www.khronos.org/news/permalink/vulkan-introduces-roadmap-2026-and-new-descriptor-heap-extension
[kh-simplifying]: https://www.khronos.org/news/permalink/simplifying-vulkan-one-subsystem-at-a-time
[kh-layouts]: https://www.khronos.org/blog/so-long-image-layouts-simplifying-vulkan-synchronisation
[kh-kosmickrisp]: https://khronos.org/blog/from-portability-to-conformance-a-new-chapter-for-layered-vulkan-on-apple
[nv-dheap]: https://developer.nvidia.com/blog/streamlining-resource-binding-with-end-to-end-support-for-vulkan-descriptor-heaps/
[dxspecs]: https://microsoft.github.io/DirectX-Specs/
[dxblog]: https://devblogs.microsoft.com/directx/
[dx-eb]: https://microsoft.github.io/DirectX-Specs/d3d/D3D12EnhancedBarriers.html
[dx-1608]: https://devblogs.microsoft.com/directx/agility-sdk-1-608-0/
[dx-agility]: https://devblogs.microsoft.com/directx/announcing-dx12agility/
[dx-agility-dl]: https://devblogs.microsoft.com/directx/directx12agility
[dx-sm66]: https://devblogs.microsoft.com/directx/hlsl-shader-model-6-6/
[dx-sm66-spec]: https://microsoft.github.io/DirectX-Specs/d3d/HLSL_SM_6_6_DynamicResources.html
[dx-rootdesc]: https://learn.microsoft.com/en-us/windows/win32/direct3d12/using-descriptors-directly-in-the-root-signature
[dx-gpuupload]: https://microsoft.github.io/DirectX-Specs/d3d/D3D12GPUUploadHeaps.html
[dx-1613]: https://devblogs.microsoft.com/directx/agility-sdk-1-613-0/
[dx-wg]: https://devblogs.microsoft.com/directx/d3d12-work-graphs/
[dx-spirv]: https://devblogs.microsoft.com/directx/directx-adopting-spir-v/
[dx-sm69]: https://devblogs.microsoft.com/directx/shader-model-6-9-retail-and-more/
[dx-1620]: https://devblogs.microsoft.com/directx/?p=14319
[dx-gdc2026]: https://devblogs.microsoft.com/directx/?p=13122
[dx-asd]: https://devblogs.microsoft.com/directx/advanced-shader-delivery-is-available-now-across-hardware
[mtl-docs]: https://developer.apple.com/documentation/metal
[wwdc-205]: https://developer.apple.com/videos/play/wwdc2025/205/
[wwdc-254]: https://developer.apple.com/videos/play/wwdc2025/254/
[mtl4-core]: https://developer.apple.com/documentation/metal/understanding-the-metal-4-core-api
[mtl4-encoder]: https://developer.apple.com/documentation/metal/mtl4commandencoder
[webgpu-tr]: https://www.w3.org/TR/webgpu/
[webgpu-history]: https://www.w3.org/standards/history/webgpu/
[gpuweb-bgl]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/spec/index.bs#L6076
[webdev-webgpu]: https://web.dev/blog/webgpu-supported-major-browsers
[chrome-next]: https://developer.chrome.com/blog/next-for-webgpu
[gpuinfo]: https://vulkan.gpuinfo.org/listextensions.php
[mesa-features]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/docs/features.txt
[android-avp]: https://developer.android.com/ndk/guides/graphics/android-vulkan-profile
