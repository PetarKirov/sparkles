# No Graphics API — the proposal (blog design)

Sebastian Aaltonen's December 16, 2025 essay that asks what a graphics API would look like if it were designed only for today's bindless, cache-coherent, pointer-capable GPUs — and answers with a ~150-line C-style prototype built on `gpuMalloc`, 64-bit root pointers, a 32-bit-indexed texture heap and barriers that name only pipeline stages.

| Field             | Value                                                                                                                                                                                                        |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Language          | C/C++-style pseudo-API (no compilable header); shaders in a CUDA/MSL-like pseudo-language with HLSL semantics                                                                                                |
| License           | None stated — a blog post, "© 2026 Sebastian Aaltonen" in the page footer                                                                                                                                    |
| Repository        | None for the proposal; the implementation is [sebbbi/NoGraphicsAPI][impl-repo] (studied in [`implementation.md`][impl])                                                                                      |
| Documentation     | [_No Graphics API_][blog] ("84 min read"), published 16 December 2025                                                                                                                                        |
| Key authors       | Sebastian Aaltonen (rendering lead; the post cites his Ubisoft and HypeHype work). The post "has been screened by several industry insiders" and was cross-checked with "GPT5 Thinking" against open drivers |
| Category          | `native-API proposal` ([tiers][c-tiers])                                                                                                                                                                     |
| Backends          | None — a paper design; argues translation from/to D3D12, Vulkan, Metal is feasible. Implemented later on Vulkan 1.4 + extensions and Metal 4                                                                 |
| Hardware floor    | Claimed: NVIDIA Turing (2018), AMD RDNA 2 (2020), Intel Alchemist (2022), Apple M1/A14 (2020), Arm Mali-G710 (2021), Qualcomm Adreno 650 (2019), Imagination PowerVR DXT (2025) — [checked below][s-floor]   |
| Revision surveyed | The page as served on 2026-12-11 (fetched and converted to text; 132 kB HTML-stripped). No version history is published                                                                                      |

> [!NOTE]
> This page treats the **blog post as a design** and runs it through the same analysis spine as
> every implemented RHI in the tree, plus a fact-check of its hardware claims and a summary of
> the reaction. The working library that followed nine months later — and what it had to drop —
> is the [implementation deep-dive][impl]. Shared vocabulary: [`../concepts.md`][concepts].
> Vulkan-specific synchronization background: [`../../vulkan/concepts.md`][vk-concepts].

---

## Overview

### What it solves

The post's diagnosis is that D3D12, Vulkan and Metal — "now 10 years old" — were designed for
"GPUs that are now 13 years old", with heterogeneous binding hardware, non-coherent caches and
compression that needed explicit decompression. Their answer was ahead-of-time persistent
objects (PSOs, descriptor sets, root signatures, vertex layouts, render-pass objects, resource
barriers with layouts). Engines, whose [RHI][c-rhi]s were immediate-mode, grew "a new
low-level graphics remapping layer" to bridge the two — hash maps from fine-grained state to
persistent objects, per-resource state tracking — and the PSO permutation count exploded. The
post's headline complaint:

> _"The PSO permutation explosion is the biggest problem we need to solve."_ ([blog][blog], "Modern APIs?")

Its claim is that modern hardware has converged enough that most of those objects can simply
be deleted: CPUs can write GPU memory directly (ReBAR/UMA), shaders dereference 64-bit pointers,
texture samplers are bindless, last-level caches are coherent, and compression no longer needs
layout transitions.

### Design philosophy

Four moves, each replacing an API object with plain memory:

1. **Memory is memory.** "We combine CUDA malloc design with CPU mapped GPU memory (UMA/ReBAR)."
   `gpuMalloc` returns a CPU-writable pointer; `gpuHostToDevicePointer` gives the GPU address.
2. **Data is structs behind pointers.** "The shader kernel receives a single 64-bit pointer,
   which we cast to our desired struct" — the [root argument][c-root] is a GPU pointer passed to
   every draw/dispatch; buffers vanish as a concept.
3. **Textures are 32-bit heap indices** into a user-allocated array of 256-bit descriptors, so a
   descriptor _range_ (a material) is one integer.
4. **Barriers describe execution, not resources.** "In reality, modern GPU hardware doesn't
   really care about individual resources." A barrier is a producer stage mask, a consumer
   stage mask and a few hazard flags.

The tone is explicitly minimalist — "My prototype API fits in one screen: 150 lines of code" —
and explicitly scoped: ray tracing, the shader language and work graphs are deferred to a
promised follow-up post, and device creation is literally elided
(`gpuCreateQueue(/* DEVICE & QUEUE CREATION DETAILS OMITTED */)`).

---

## How it works

**Structure of the post.** Twenty-four sections: an industry history (Mantle → D3D12/Vulkan,
"porting existing DirectX 11 renderers to DirectX 12 often resulted in performance
regression" at Ubisoft), a hardware history (Voodoo 2 → GCN → RDNA → mesh shaders), then one
section per API concept (memory, data, root arguments, texture bindings, shader pipelines,
static constants, barriers and fences, command buffers, graphics shaders, raster pipelines,
graphics shader bindings, rasterizer state, indirect drawing, render passes), the prototype
header, and closing sections on tooling, translation layers, minimum hardware and the
conclusion. An appendix gives the bump allocator used by every example.

**A dispatch.** The root-arguments example is the whole model in fifteen lines: a shared struct,
a bump allocation in mapped memory, pointer arithmetic on GPU addresses, and a kernel whose
only parameter is the struct pointer.

```cpp
// Common header...
struct alignas(16) Data
{
    float16x4 color;       // 16-bit float vector
    uint16x2 offset;       // 16-bit integer vector
    const uint8* lut;      // pointer to 8-bit data array
    const uint32* input;
    uint32* output;
};
// CPU code...
gpuSetPipeline(commandBuffer, computePipeline);
auto data = myBumpAllocator.allocate<Data>();
data.cpu->lut = luts.gpu + 64; // GPU pointers support pointer math (no need for offset API)
data.cpu->input = input.gpu;
data.cpu->output = output.gpu;
gpuDispatch(commandBuffer, data.gpu, uvec3(128, 1, 1));
// GPU kernel...
[groupsize = (64, 1, 1)]
void main(uint32x3 threadId : SV_ThreadID, const Data* data)
{
    data->output[threadId.x] = data->input[threadId.x];
}
```

**The prototype header** (abridged from the "Prototype API" section; the full listing declares
seven opaque handles, thirteen enums, nine structs and about forty functions):

```cpp
// Memory
void* gpuMalloc(size_t bytes, MEMORY memory = MEMORY_DEFAULT);
void* gpuMalloc(size_t bytes, size_t align, MEMORY memory = MEMORY_DEFAULT);
void gpuFree(void *ptr);
void* gpuHostToDevicePointer(void *ptr);
// Textures
GpuTextureSizeAlign gpuTextureSizeAlign(GpuTextureDesc desc);
GpuTexture gpuCreateTexture(GpuTextureDesc desc, void* ptrGpu);
GpuTextureDescriptor gpuTextureViewDescriptor(GpuTexture texture, GpuViewDesc desc);
// Pipelines
GpuPipeline gpuCreateComputePipeline(ByteSpan computeIR);
GpuPipeline gpuCreateGraphicsPipeline(ByteSpan vertexIR, ByteSpan pixelIR, GpuRasterDesc desc);
GpuPipeline gpuCreateGraphicsMeshletPipeline(ByteSpan meshletIR, ByteSpan pixelIR, GpuRasterDesc desc);
// Commands
GpuCommandBuffer gpuStartCommandRecording(GpuQueue queue);
void gpuSetActiveTextureHeapPtr(GpuCommandBuffer cb, void *ptrGpu);
void gpuBarrier(GpuCommandBuffer cb, STAGE before, STAGE after, HAZARD_FLAGS hazards = 0);
void gpuSignalAfter(GpuCommandBuffer cb, STAGE before, void *ptrGpu, uint64 value, SIGNAL signal);
void gpuWaitBefore(GpuCommandBuffer cb, STAGE after, void *ptrGpu, uint64 value, OP op,
                   HAZARD_FLAGS hazards = 0, uint64 mask = ~0);
void gpuDispatch(GpuCommandBuffer cb, void* dataGpu, uvec3 gridDimensions);
void gpuDrawIndexedInstanced(GpuCommandBuffer cb, void* vertexDataGpu, void* pixelDataGpu,
                             void* indicesGpu, uint32 indexCount, uint32 instanceCount);
void gpuDrawMeshlets(GpuCommandBuffer cb, void* meshletDataGpu, void* pixelDataGpu, uvec3 dim);
```

The listing is pseudo-code rather than a compilable header: `GpuRenderPassDesc` is used but
never defined; the `Stencil` struct's `OP failOp = OP_KEEP` names a stencil operation absent
from the `OP` comparison enum; `gpuMemCpy(GpuCommandBuffer cb, void* destGpu, void* srcGpu,)`
has no size parameter; and `gpuSubmit(queue, commandBuffers)` lacks the semaphore/value pair the
frames-in-flight example passes to it. None of this affects the argument, but it is why the
implementation had to design rather than transcribe.

---

## Resources and memory

**Proposal.** A CUDA-style allocator with three memory kinds — `MEMORY_DEFAULT` (CPU-mapped,
write-combined GPU memory), `MEMORY_GPU` (private, for textures and large buffers),
`MEMORY_READBACK` (CPU-cached) — and default 16-byte alignment. There is no buffer object at
all; GPU addresses support ordinary pointer arithmetic, removing the "buffer + offset" pair from
every API. Small per-frame data (draw arguments, uniforms, descriptors) is written straight into
mapped memory through a user-land bump allocator; large data is staged and copied with
`gpuMemCpy`.

**Textures stay objects but are placed.** "GPUs store textures in a swizzled layout similar to
Morton-order" and with lossless compression (DCC), so textures are created _into_ a
`gpuMalloc(MEMORY_GPU)` allocation sized by `gpuTextureSizeAlign`, and uploaded with a copy
command. A CPU-side `GpuTexture` remains because "the triangle rasterizer units of all modern
GPUs are not yet bindless" — render-target binding still needs driver command packets.

**Criticism of Vulkan's ordering.** "there's a design flaw in Vulkan: You have to create your
texture/buffer object first. Then you can ask which heap types are compatible with the new
resource." The proposal makes size/alignment a pure function of the description. (Vulkan 1.3's
`vkGetDeviceImageMemoryRequirements` from `maintenance4` already answers the question without an
object; the post does not mention it, and the implementation's `get_texture_size_align` is
built on it.)

**Address translation cost.** The post is candid that `gpuHostToDevicePointer` "is not free"
(likely a driver hash map) and recommends caching `{cpu, gpu}` pairs per allocation — the
pattern of its appendix bump allocator.

**Upload paths.** ReBAR/UMA direct writes for small data, staging copies for textures and large
buffers. `VK_EXT_host_image_copy` is discussed and rejected as a general replacement because it
cannot produce DCC-compressed data. Discrete GPUs without ReBAR (a 256 MB BAR window) are not
discussed; the [implementation][impl] has to tell those users to "minimize CPU-visible data".
See [upload paths][c-upload].

---

## Binding model

**Root pointer.** One 64-bit pointer per draw/dispatch; "Our root struct has no hard size
limit"; drivers are expected to keep preloading the first bytes into scalar/uniform registers as
they do for root constants today. No separate UBO type: compiler uniformity analysis decides
scalar loads. Raster draws take **two** roots — `vertexDataGpu` and `pixelDataGpu` — so each
stage reads only its own data.

**Textures.** A user-allocated `GpuTextureDescriptor` array (`gpuMalloc<GpuTextureDescriptor>(65536)`),
filled by `gpuTextureViewDescriptor` and bound with `gpuSetActiveTextureHeapPtr`. Because a
descriptor _range_ is one 32-bit base index, "a single 64-bit GPU pointer, pointing to a
material data struct (containing material properties + 32-bit texture heap start index)"
replaces descriptor sets and descriptor tables. Samplers are embedded in the shader as values
(`Sampler sampler = {.minFilter = LINEAR, .magFilter = LINEAR}`), Metal-style. Non-uniform
indices still need `NonUniformResourceIndex`; buffers never do, because they are pointers.

**What is deleted.** Descriptor sets, set layouts, pipeline layouts, root signatures,
push-constant ranges, vertex buffers and vertex-input layouts ("We simply replace the vertex
buffers with standard C/C++ structs. No API is required."). The index buffer stays, for the
post-transform-cache/deduplication hardware. See [binding models][c-binding] and
[bindless and descriptor heaps][c-bindless].

**Compared with existing APIs.** The post itself ranks the options: D3D12 SM 6.6
`ResourceDescriptorHeap` "doesn't allow direct CPU or compute shader write access to the
descriptor heap memory"; `VK_EXT_descriptor_buffer` (2022) "is similar to my proposal" but was
not core; Metal 4 gives 64-bit `gpuResourceID`s but "users can't allocate texture descriptors in
contiguous ranges", so "The user has to write a 64-bit texture handle for each texture
separately". Two of those three judgements have since moved: Khronos released
`VK_EXT_descriptor_heap` (spec 1.4.340, 2026-01-23), which marks `VK_EXT_descriptor_buffer`
`deprecatedby="VK_EXT_descriptor_heap"` in the registry ([`vk.xml`][vkxml-db]); and the
implementation reaches contiguous Metal 4 ranges through `MTLTextureViewPool`, whose slots have
contiguous resource IDs ([implementation, binding model][impl-binding]).

---

## Pipelines and shaders

**PSO contents.** Compute: shader IR only. Graphics: vertex (or meshlet) IR, pixel IR and a
`GpuRasterDesc` of topology (list/strip/fan), cull mode, alpha-to-coverage, dual-source blending,
sample count, depth/stencil formats and colour-target formats with an optional embedded blend
state. Depth-stencil state and blend state become **separate objects** set on the command
buffer, "Metal-style": the post argues these are rasterizer/ROP command packets, not shader
microcode, so baking them multiplies PSOs for nothing. It reports that HypeHype's Vulkan PSO
backend shrank from about 400 lines to 18 under this model. See
[PSO explosion][c-pso] and [dynamic state][c-dynamic].

**Static constants** are a plain C struct passed at pipeline creation and laid out like a shader
struct, replacing specialization-constant syntax and allowed to change the shader's I/O (unlike
Vulkan spec constants, which "can't modify the descriptor set layouts").

**Stages.** Only vertex+pixel and mesh+pixel. Geometry and tessellation are dismissed — "The
graphics community widely considers these shader types as failed experiments" — and the
post goes further, hoping to replace the "16 shader entry points" with composable intrinsics in
the manner of CUDA's single kernel entry point. The mesh+pixel path acknowledges that mobile
tilers bin per triangle and find meshlets "too coarse grained", which "is the main reason mobile
GPU vendors haven't been keen to adapt the desktop centric mesh shader API".

**Shader language.** Not specified. Examples use "a C/C++ style shading language similar to CUDA
and Metal MSL", and the post blames HLSL and GLSL for having no pointers: "BDA will remain a
niche until HLSL and GLSL support pointers natively." The shader framework is deferred to a
follow-up post. Pipeline caching, reflection and cross-compilation are out of scope; the
argument is that a smaller PSO makes caches smaller, not that caches go away.

---

## Synchronization

**Resource-free barriers.** `gpuBarrier(cb, STAGE before, STAGE after, HAZARD_FLAGS)` with three
hazard flags — `HAZARD_DRAW_ARGUMENTS` (stall the command-processor prefetcher),
`HAZARD_DESCRIPTORS` (invalidate descriptor caches after GPU descriptor writes) and
`HAZARD_DEPTH_STENCIL` (HiZ/depth caches after compute writes). The justification is an
architectural history: GCN's non-coherent ROP caches and DCC that samplers could not read forced
per-resource decompress-and-flush barriers; RDNA "has a coherent L2$ covering all memory
operations" with a (de)compressor between L2 and L0, so "Layout transitions are no longer
needed". The post notes that the GPU's barrier packet "contains no information about textures or
buffers at all. The resource list is consumed solely by the driver." See
[barriers: resource lists vs. global][c-barriers] and [image layouts][c-layouts].

**Exceptions it admits.** "Some GPUs still need to decompress data in special cases" (copies,
clears with a changed fast-clear colour) — handled because copy and clear commands take the
resource anyway.

**Split barriers on memory.** `gpuSignalAfter(cb, stage, ptr, value, SIGNAL_ATOMIC_MAX|OR|SET)`
and `gpuWaitBefore(cb, stage, ptr, value, OP, hazards, mask)` use any 64-bit GPU word as a
counter — timeline-semaphore semantics inside a command stream, with multi-producer bitmasks,
and "no persistent API object". This replaces `VkEvent` and D3D12 split barriers, which "see
barely any use".

**CPU↔GPU.** Timeline semaphores only (`gpuCreateSemaphore(initValue)`,
`gpuWaitSemaphore`), credited to D3D12. Queues are mentioned but not designed (no queue
families, no ownership). No render graph: "Users only describe the queue execution
dependencies: producer and consumer stage masks." See [timeline semaphores][c-timeline].

---

## Commands and submission

**Transient command buffers.** "Persistent command buffer objects can be removed. That API
complexity didn't provide anything worth using." `gpuStartCommandRecording(queue)` returns a
buffer that dies after execution, as in Metal and WebGPU. See
[transient command buffers][c-transient].

**Render passes are kept** — "doesn't add notable API complexity" — as begin/end with
attachments and load/store/clear, because tilers need load/store actions and the rasterizer is
not bindless. Begin/end emit no barriers. D3D12's RTV/DSV heaps are "just an API abstraction".
Vulkan subpasses are called a misstep; framebuffer fetch is the proposed mobile primitive. See
[render passes and tile-based GPUs][c-passes].

**Indirect work.** Every indirect argument, including the roots, is a GPU pointer:
`gpuDrawIndexedInstancedIndirectMulti(cb, dataVxGpu, vxStride, dataPxGpu, pxStride, argsGpu,
drawCountGpu)` gives each draw its own roots by stride ("Stride = 0 naturally means that the same
root data is replicated for each draw"). The post states "DirectX 12, Vulkan and Metal don't
support indirect root arguments" and that "The lack of indirect shader selection is a significant
limitation in the current PC and mobile graphics APIs"; work graphs and indirect command buffers
are deferred. (Both statements are qualified [below][s-factcheck].)

**Multithreading and async compute** are not discussed beyond "queue".

---

## Presentation and device lifecycle

Not applicable, because the post does not design them: device and queue creation are an
elided comment, there is no swapchain, surface, frame pacing or presentation call, and device
loss is not mentioned. Headless use is implicit (every example is compute or offscreen). The
implementation had to add all of this; its comparison page says simply "Presentation is outside
the post" ([implementation][impl-present]). See [device loss][c-loss].

---

## Portability and hardware floor

### The claimed floor

The "Min spec hardware" section names one architecture per vendor and what it brings:

| Vendor      | Claimed floor          | Year | Post's reason                                                                                    |
| ----------- | ---------------------- | ---- | ------------------------------------------------------------------------------------------------ |
| NVIDIA      | Turing (RTX 20)        | 2018 | ray tracing, mesh shaders, raw memory paths, scalar unit; ReBAR "officially" only from RTX 30    |
| AMD         | RDNA 2 (RX 6000)       | 2020 | mesh shaders, ray tracing; RDNA 1 already had coherent L2 and generic DCC paths; ReBAR (SAM)     |
| Intel       | Alchemist / Xe1        | 2022 | "first Intel chips with SM 6.6 global indexable heap support"; mesh, RT, ReBAR/UMA               |
| Apple       | M1 / A14               | 2020 | Metal 4.0: UMA, 64-bit pointers and texture handles in memory, residency sets                    |
| Arm         | Mali-G710              | 2021 | CSF frontend, multi-draw indirect, faster non-uniform sampling; BDA and descriptor buffer        |
| Qualcomm    | Adreno 650             | 2019 | BDA, descriptor buffer, unified image layouts "with the latest Turnip open source drivers"       |
| Imagination | PowerVR DXT (Pixel 10) | 2025 | "first architecture that supports Vulkan descriptor buffer and buffer device address extensions" |

### Fact-check of the hardware and API claims

Checked against the Vulkan registry clone (Vulkan-Docs `a8b088a`, 2026-10-23), the
implementation's driver table (2026-09-05), and the other primary sources cited per row.

| Claim in the post                                                                                  | Evidence                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Verdict                                                         |
| -------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------- |
| BDA "is not a part of core Vulkan 1.4"                                                             | `bufferDeviceAddress` is a Vulkan 1.2 core feature and is listed under `VK_VERSION_1_3`'s "Feature requirements" in [`vk.xml` L21290–L21323][vkxml-bda] — mandatory since 1.3                                                                                                                                                                                                                                                                                                         | **Incorrect** (core since 1.2, required since 1.3)              |
| `VK_KHR_unified_image_layouts` arrived in 2025                                                     | Listed under "New Extensions" in the June 6, 2025 1.4.317 spec update ([`ChangeLog.adoc`][vkdocs-changelog]); it "guarantees that using the `VK_IMAGE_LAYOUT_GENERAL` layout everywhere possible is just as efficient" ([appendix][vkdocs-unified])                                                                                                                                                                                                                                   | Correct                                                         |
| `VK_EXT_descriptor_buffer` (2022) is "similar to my proposal"                                      | Since 2026-01-23 the registry marks it `deprecatedby="VK_EXT_descriptor_heap"` ([`vk.xml`][vkxml-db]); the heap extension's proposal lists descriptor-buffer "warts" (image views still required, unclear constant paths, low cross-vendor consistency) ([proposal][vkdocs-heap-proposal])                                                                                                                                                                                            | Correct then; **superseded**                                    |
| "DirectX 12, Vulkan and Metal don't support indirect root arguments"; no indirect shader selection | `VK_EXT_device_generated_commands` has `PUSH_CONSTANT`, `PUSH_DATA` and `EXECUTION_SET` (shader/pipeline switch) tokens ([`vk.xml` L7449–L7452][vkxml-dgc]); D3D12 `ExecuteIndirect` can change root constants and root CBV/SRV/UAV addresses ([`D3D12_INDIRECT_ARGUMENT_TYPE`][d3d12-indirect])                                                                                                                                                                                      | **Overstated** — exists in extensions/ExecuteIndirect, not core |
| Modern barriers need no resource list; layout transitions unnecessary                              | True for drivers that advertise `VK_KHR_unified_image_layouts`; the extension is optional, so a portable Vulkan API must still emit layouts or accept `GENERAL` without that guarantee. The implementation uses `GENERAL` everywhere and treats the extension as an optimization ([implementation][impl-sync])                                                                                                                                                                        | Correct direction; **not a portable guarantee yet**             |
| RDNA 2, Intel Alchemist "support everything we need"                                               | Hardware: plausibly. Drivers (2026-09-05): Windows RDNA 2 lacks `VK_EXT_descriptor_heap`; the checked Intel Arc Windows report lacks the required extensions; both work on Mesa RADV/ANV 26.2+ ([implementation README L134–L165][impl-hw])                                                                                                                                                                                                                                           | **Hardware yes, drivers no** (on Windows)                       |
| Mali-G710, Adreno 650, PowerVR DXT as the mobile floor                                             | No Android path exists in the implementation; Mesa's turnip (Adreno) and PanVK (Mali) expose neither descriptor heaps nor mesh shaders, and gpuinfo shows `VK_EXT_descriptor_heap` on 1.96% of Android reports ([below][s-sw])                                                                                                                                                                                                                                                        | **Not met by drivers in 2026**; untested by the author          |
| Arm and Intel "don't yet have a per-lane heap index mode"; AMD needs a scalarization loop          | Mesa's compilers agree: RADV, ANV and PanVK lower non-uniform descriptor access to a waterfall loop ([`radv_shader.c`][mesa-radv-nu], [`anv_shader_compile.c`][mesa-anv-nu], [`panvk_vX_shader.c`][mesa-panvk-nu]); NVK lowers only before Turing ([`nvk_shader.c`][mesa-nvk-nu]); ir3 (Adreno) sets a per-instruction non-uniform flag ([`ir3_compiler_nir.c`][mesa-ir3-nu]); GPUOpen: on AMD "the descriptors are always stored in scalar registers" ([GPUOpen][gpuopen-waterfall]) | **Consistent with open drivers** (no vendor ISA doc checked)    |
| Vertex fetch "emulated" by most vendors, so vertex buffers can go                                  | Not checked against vendor documentation here; Tom Forsyth's reply argues pointer-fetched vertex data shifts cost into larger, more complex caches ([Reception][s-reception])                                                                                                                                                                                                                                                                                                         | **Contested**, unverified either way                            |
| `VK_EXT_host_image_copy` "is currently only available on UMA architectures"                        | Sascha Willems replied that it works on non-UMA hardware with ReBAR; the author did not dispute it ([Bluesky thread][bsky])                                                                                                                                                                                                                                                                                                                                                           | **Disputed**                                                    |
| Apple M1/A14 run Metal 4                                                                           | Implementation README: "Requires Metal 4 … Apple GPU family 7 or newer", M1/A14 and newer ([README][impl-hw])                                                                                                                                                                                                                                                                                                                                                                         | Correct (OS 26+ required)                                       |

### Software rasterizers and translation layers

The proposal names translation layers (ANGLE, Proton, MoltenVK) only as evidence that its
model can be layered under older APIs or over Metal; it says nothing about software
rasterizers. What matters in practice is whether a driver exposes the extensions the
[implementation][impl] needs — `VK_EXT_descriptor_heap`, `VK_KHR_shader_untyped_pointers`,
`VK_EXT_mesh_shader` on Vulkan 1.4 — plus the optional `VK_KHR_device_address_commands` and
`VK_KHR_unified_image_layouts`. Mesa's [`docs/features.txt`][mesa-features] (commit
`47d7b9df`, 2026-12-10) and release notes give this picture:

| Driver                        | Descriptor heap   | Mesh shader   | Untyped pointers | Device-address commands | Unified layouts | Source                                            |
| ----------------------------- | ----------------- | ------------- | ---------------- | ----------------------- | --------------- | ------------------------------------------------- |
| lavapipe (llvmpipe, Mesa)     | yes, Mesa 26.2    | yes           | yes, Mesa 26.2   | yes, Mesa 26.2          | yes, Mesa 25.3  | [features.txt][mesa-features], [26.2.0][mesa-262] |
| RADV (AMD, Mesa)              | default from 26.2 | yes           | yes, 25.3        | yes, 26.1               | GFX11+ only     | [features.txt][mesa-features], [26.2.0][mesa-262] |
| ANV (Intel, Mesa)             | default from 26.2 | gfx12.5+      | yes, 25.3        | yes, 26.2               | no              | [features.txt][mesa-features]                     |
| NVK (NVIDIA, Mesa)            | no                | yes, 26.2     | yes              | yes, 26.3               | yes             | [features.txt][mesa-features]                     |
| turnip (Adreno), PanVK (Mali) | no                | no            | PanVK v9+        | no                      | yes             | [features.txt][mesa-features]                     |
| KosmicKrisp (Vulkan on Metal) | no                | no            | yes              | no                      | yes             | [features.txt][mesa-features]                     |
| MoltenVK 1.4.2 (2026-07-20)   | no                | open PR #2842 | not listed       | not listed              | not listed      | [`Whats_New.md`][mvk-new], [PR #2842][mvk-mesh]   |

Consequences:

- **lavapipe can host the whole model.** From Mesa 26.2.0 (2026-08-05, "lavapipe: Implement
  VK_EXT_descriptor_heap", "lavapipe: KHR_device_address_commands", "lavapipe: Implement
  VK_KHR_shader_untyped_pointers") the CPU rasterizer exposes every extension the implementation
  requires, so a headless NoGraphicsAPI-style backend can be tested in CI without a GPU. Whether
  the implementation's other checks pass on lavapipe (it also requires a `DEVICE_LOCAL |
HOST_VISIBLE | HOST_COHERENT` memory type, which a CPU driver trivially has) was **not run**
  here.
- **Apple via Vulkan is out.** Neither MoltenVK nor KosmicKrisp has descriptor heaps or mesh
  shading; NoGraphicsAPI calls MoltenVK "intentionally unsupported" and goes native Metal 4
  instead. MoltenVK does support buffer device address (on Tier 2 argument-buffer GPUs) and
  timeline semaphores ([runtime user guide][mvk-guide]), so a pointer-root model _without_
  descriptor heaps remains possible there.
- **Mobile Vulkan is out for now.** gpuinfo reports `VK_EXT_descriptor_heap` on 1.96% of Android
  reports versus 28.87% Windows and 39.08% Linux ([gpuinfo][gpuinfo-heap], 2026-12-11); Khronos'
  SIGGRAPH 2026 slides target a `VK_KHR_descriptor_heap` "by end of 2026, including Android
  implementations" ([slides][kh-sigg26]).
- **SwiftShader and WARP** were not checked; WARP is a D3D12 driver and therefore outside a
  Vulkan-based implementation anyway.

### Tile-based GPUs

The post is TBDR-aware (render passes kept, framebuffer fetch proposed, the mesh-shader caveat,
vertex shaders "still important for mobile") but specifies no memoryless/transient attachment,
no tile-memory API and no subpass. Its mobile floor rests on `VK_EXT_descriptor_buffer`, which the
Vulkan registry has since deprecated in favour of an extension that needs new drivers.

### Feature querying

None. The proposal is a fixed feature set by design; anything below the floor is out of scope.
The implementation follows suit ("Avoid optional feature flags, feature queries, and fallback
paths") but in practice had to make two extensions optional. See
[hardware baseline][c-baseline].

---

## Tooling and validation

**Debugging pointers.** The post argues pointer-based data is _more_ debuggable: "The debugger is
able to follow 64-bit pointer chains and use the debug symbol data provided by your compiler",
citing Xcode's Metal debugger, which can follow a handle stored in any struct and visualize the
texture.

**Capture/replay.** It identifies the real tooling cost correctly: a replayer gets different GPU
virtual addresses, so "A modern API needs special replay memory allocation APIs that force the
replayer to mirror the exact GPU virtual memory layout" — D3D12 `RecreateAt` and Vulkan
`VkMemoryOpaqueCaptureAddressAllocateInfo` — and "A public API is preferable as it allows open
source tools like RenderDoc to function."

**Robustness and security.** Raw pointers raise no cross-process risk: "This is not possible due
to virtual memory. You can only access your own memory pages." Out-of-bounds access becomes a
page fault and a crash, "familiar to C/C++ programmers"; robustness, where needed, is
`ptr + size` pairs with clamping, "exactly how WebGPU is implemented". This is the point at
which the design and the web/sandboxed use case part ways (see [Reception][s-reception]).

**Validation.** No validation story is proposed. With no resource lists, a validation layer
cannot check barriers per resource; the synchronization-validation approach of
[Vulkan's syncval][vk-syncval] would need address-range tracking instead.

---

## Overhead

**No measurements.** The post gives no benchmark of its own design. Its quantitative claims are
about the status quo: PSO caches "can exceed 100GB" per user, raw loads have "up to 2x higher
throughput and up to 3x lower latency than texel buffers", and a HypeHype PSO backend shrank
~400 → 18 lines.

**By construction.** Per draw: write a root struct into mapped memory, pass one pointer. No
descriptor allocation, no hashing of state, no per-resource tracking, no ref-counting. The cost
moves to the application (allocators, lifetimes) and to the driver's PSO compile (fewer PSOs,
but each one compiled without knowledge of vertex layout or bindings, so with less dead-code
elimination — a cost the post concedes for its separate depth/blend objects).

---

## API surface and ergonomics

**Size.** "My prototype API fits in one screen: 150 lines of code", against "a ~2700 line API
(Emscripten C header)" for WebGPU and "~20,000 lines" for the Vulkan header — a fair contrast of
concepts, less fair of line counts, since the prototype omits device creation, presentation,
formats, queries, ray tracing and errors. The implementation's header, which adds those, is 835
lines ([implementation][impl-api]).

**Shape.** C-style free functions, opaque handles for the few remaining objects (pipeline,
texture, depth-stencil state, blend state, queue, command buffer, semaphore), C structs with
defaults, raw `void*` GPU pointers. From D this would be the easiest RHI shape in the survey to
bind: plain `extern(C)` functions and POD structs, no vtables, no templates beyond
`gpuMalloc<T>` sugar.

**Who it is for.** Engine programmers comfortable with manual lifetime management and CUDA-like
code. The ergonomic burden of correctness (no tracking, raw pointers, global barriers) is
deliberately moved to the user, in exchange for removing the API-side remapping layer.

---

## Strengths

- **A coherent, falsifiable thesis**: every deleted object is tied to a specific hardware change
  (coherent L2, readable DCC, ReBAR/UMA, bindless samplers), so each deletion can be checked
  vendor by vendor.
- **Attacks the PSO explosion at its sources** — vertex layouts, binding layouts, depth/stencil
  and blend state — rather than with caches.
- **Unifies binding**: one pointer per draw replaces push constants, root constants, root
  descriptors, descriptor sets and vertex buffers; one integer replaces a descriptor table.
- **Maps directly to how engines already work** (bump-allocated per-frame data, bindless
  materials, GPU-driven rendering), shrinking the RHI's remapping layer.
- **Influential and partly vindicated**: its direction matches the Vulkan registry's 2025–2026
  additions (`VK_KHR_unified_image_layouts`, `VK_EXT_descriptor_heap` with push data and
  push-address mapping, `VK_KHR_device_address_commands`), and the author shipped a working
  implementation on two native APIs within nine months.
- **Honest about residual hardware**: keeps index buffers, render passes, CPU texture objects and
  copy/clear decompression where hardware still needs them.

## Weaknesses

- **Paper design with gaps**: no device creation, presentation, device loss, ray tracing,
  shading language, MSAA resolve, sparse/virtual memory, queries or debug naming; the header is
  not compilable as written.
- **Hardware-floor claims run ahead of drivers**: on Windows in September 2026, RDNA 2 and Intel
  Arc drivers lacked the extensions the model needs; mobile is unimplemented; BDA's core status
  is misreported.
- **Raw pointers trade safety for speed**: page faults as the failure mode, no bounds, no
  per-resource validation — unsuitable as-is for sandboxed or web contexts and harder for
  validation layers.
- **Global barriers over-synchronize** on hardware that still benefits from per-resource
  information (decompression, cache domains), and still require correct stage masks — the
  hardest part of barriers for most users.
- **Several primitives have no native equivalent**: GPU-memory split barriers, GPU-written
  descriptors on Metal, C-struct static constants — all dropped by the implementation.
- **Mobile tension**: mesh shading and pointer-heavy data paths are where tile-based GPUs are
  weakest, yet the post's floor includes three mobile architectures.

## Key design decisions and trade-offs

| Decision                                                        | Rationale                                                        | Trade-off                                                                                  |
| --------------------------------------------------------------- | ---------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| `gpuMalloc`/`gpuFree` + CPU-mapped default memory               | ReBAR/UMA make GPU memory CPU-writable; CUDA proved the model    | 256 MB BAR limit on non-ReBAR systems; write-combined memory must never be read by the CPU |
| Delete buffer objects; pointers everywhere                      | Removes descriptors for buffers, offsets, alignment queries      | No bounds checking; needs pointer-capable shading languages; replay needs fixed VAs        |
| Root = one 64-bit pointer (two for raster)                      | One mechanism replaces five; no size limit                       | Relies on drivers to preload root data into scalar registers                               |
| Texture heap = user memory of 256-bit descriptors, 32-bit index | Ranges as one integer; GPU-writable descriptors                  | Metal exposes no descriptor bytes; descriptor size/stride is vendor-specific               |
| Embedded sampler values                                         | Matches Metal; no sampler heap                                   | Vulkan/D3D12 samplers live in heaps; static samplers limit runtime variation               |
| Barriers = stage masks + 3 hazard flags                         | Hardware ignores resource identity on coherent-L2 GPUs           | Over-sync on GPUs that care; layouts still needed where unified layouts are not guaranteed |
| GPU-memory split barriers                                       | Timeline semantics inside a command stream, no `VkEvent` objects | No native equivalent in Vulkan; not implementable portably today                           |
| Transient command buffers                                       | Engines never reused recorded buffers                            | Driver must manage pools internally                                                        |
| Separate depth-stencil and blend objects; minimal PSO           | Fewer permutations; these are command packets, not microcode     | Less dead-code elimination; blend is baked into shaders on some hardware                   |
| No vertex buffers                                               | Vertex fetch is shader code on most GPUs                         | Loses fixed-function fetch where it exists; each shader hard-codes its vertex format       |
| Vertex+pixel and mesh+pixel only                                | Geometry/tessellation are "failed experiments"                   | Drops features legacy content uses; mesh shading is weak on tilers                         |

## Reception, critiques and follow-ups

**Scale.** The Hacker News submission of 2025-12-16 drew 845 points and 183 comments
([HN 46293062][hn]); Aaltonen's Bluesky announcement 475 likes and 193 reposts ([Bluesky][bsky]).
The repository's own HN submissions (2026-09-05) drew almost nothing. Counts are as reported by
the HN Algolia and Bluesky public APIs on 2026-12-11.

**Broad agreement on the pain points.** Commenters largely agreed that PSOs and barriers are the
problem: "This is a fantastic article that demonstrates how many parts of vulkan and DX12 are no
longer needed" (vblanco, HN); "These APIs are one of the biggest pain points of making games"
(Jonathan Blow, [X][blow]); Adam Sawicki (AMD, author of VMA) called it "VISIONARY"
([Bluesky][sawicki]).

**Mobile and tilers — the main objection.** The dominant HN thread was that one API cannot fit
both desktop and tile-based mobile GPUs: "Vulkan written to take full advantage of desktop GPUs
is wildly incompatible with most mobile GPUs" (jsheard); render passes and subpasses "remain
critical for performance on tiled GPUs" (p_l); "Many mobile GPUs still do not support
VK_KHR_dynamic_rendering or VK_EXT_shader_object" (CupricTea); flohofwoe proposed a separate
"VulkanES". A minority argued the opposite: "The primary difference between mobile & desktop is
performance, not feature set" (kllrnohj). The driver table [above][s-sw] supports the sceptics
for 2026: no mobile Vulkan driver exposes descriptor heaps or mesh shaders in Mesa, and Android
coverage on gpuinfo is under 2%.

**Hardware nuance.** Tom Forsyth (Larrabee) answered on Bluesky that "there's still a lot of
goodness a HW-specific driver can do to fine-tune flows through the system and avoid thrashing
caches", and that when vertex and pixel inputs "just become reads and writes… GPUs have to grow
their cache sizes and complexities" — the strongest architectural counterpoint to deleting
vertex buffers and per-resource information.

**Factual corrections, accepted by the author.** Sascha Willems pointed out that
`VK_EXT_host_image_copy` does work on non-UMA hardware with ReBAR, against the post's "only
available on UMA architectures"; Nick Driscoll noted that buffer device address has been core
since Vulkan 1.2, and Aaltonen agreed it "needs clarification" (both in the [Bluesky
thread][bsky]). Neither correction had been applied to the post as served on 2026-12-11.

**"Just use CUDA."** A recurring reply, which the author half-embraced: asked for even more
minimalism, he answered "We already have that API. It is called CUDA :)" ([Bluesky][bsky]).

**Written responses.** Peter Cawley's ([corsix][corsix], 2026-01-05) "Thoughts on No Graphics
API" is broadly supportive ("yep, this all seems sensible") but asks for multi-GPU, cross-process
sharing and memory pinning, and warns about write-combined memory pitfalls. Mason Remaley's
["It's Not About the API"][remaley] (2026-02-07) agrees with the direction. Kevin Gibson's
["Loon GPU"][loon] (2026-05-02) is an independent bindless layer on Vulkan and Metal: it adopted
the model, notes of the post's GPU-memory split barriers that "there's nothing similar to this in
existing APIs", dropped optimal image layouts, and reports that debugging became the priority
because bindless removes the driver's help. Other independent ports exist
([`UnNabbo/no_api`][no-api], [`LeonardoTemperanza/no_gfx_api`][no-gfx-api] in Odin).

**What was not found.** No published rebuttal from a WebGPU, browser-security or mobile-vendor
perspective, and no Reddit thread surfaced through search; the named Vulkan driver developers we
looked for left no public comment on Bluesky, but several of them are listed contributors to the
Khronos extensions below. X and Mastodon were not searchable, so absence there is unverified.

**Khronos: convergent, not a reply.** Five weeks after the post, Khronos released
`VK_EXT_descriptor_heap` with the Vulkan Roadmap 2026 milestone (spec 1.4.340/1.4.341,
2026-01-23, [`ChangeLog.adoc`][vkdocs-changelog]; [announcement][kh-heap-blog]). It replaces
descriptor sets, set layouts, pipeline layouts, push descriptors and descriptor buffers with one
resource heap and one sampler heap in ordinary memory, and push constants with _push data_ — "This
extension also eliminates descriptor sets and pipeline layouts completely"
([appendix][vkdocs-heap]). Tobias Hector's follow-up blog puts it as "Descriptor heaps are just
memory, descriptors are just data" ([Khronos blog][kh-simplify]). `VK_KHR_device_address_commands`
("use device addresses in place of buffer objects for most functionality",
[appendix][vkdocs-dac]) followed on 2026-03-13. This is the same direction as the post, but the
work predates it — the heap extension's metadata records a last-modified date of 2024-06-12 and
its proposal cites Faith Ekstrand's 2022 ["Descriptors are hard"][gfxstrand-descriptors] — and no
Khronos material reviewed here mentions the post. Notably, the Roadmap 2026 profile requires
`VK_KHR_shader_untyped_pointers` but **not** descriptor heaps, device-address commands, unified
image layouts or mesh shaders ([`Roadmap-2026.adoc`][vkdocs-roadmap]); Khronos' SIGGRAPH 2026
slides say the next core version is "aiming to include Descriptor Heaps, Shader Objects"
([slides][kh-sigg26]). NVIDIA shipped descriptor-heap support in its 610+ drivers
([NVIDIA blog][nv-heap]).

**Microsoft.** No comparable D3D12 binding overhaul: Shader Model 6.9 (2026-02-26) and 6.10
(general availability 2026-12-02) added long vectors, shader execution reordering and matrix
operations ([DirectX blog][dx-blog]); HLSL pointers remain Vulkan-only (`vk::BufferPointer`,
proposal 0010). "DirectX 13" exists only as a wish in replies.

**Aaltonen's follow-ups.** The promised shader-framework and WebGPU posts had not appeared by
2026-12-11 (the post is still the only entry on [his blog][blog-index]). The implementation
appeared instead: repository created 2026-08-31, announced 2026-09-05, described on GitHub as
"As close as possibly to my 'No Graphics API' blog post and the SIGGRAPH talk" — a SIGGRAPH 2026
talk whose title and session were **not verified** here.

## Relevance to sparkles

- **The data model is reachable on core Vulkan.** Root-pointer-per-draw needs only buffer device
  address (required since Vulkan 1.3) and a push constant holding the address; a bindless texture
  array needs descriptor indexing (core 1.2). Neither needs `VK_EXT_descriptor_heap`, so a
  sparkles RHI can adopt the _API shape_ — `gpuMalloc`-style heaps with `{cpu, gpu}` pointers,
  shared D structs, resource-free barriers over `GENERAL` layouts — while still running on
  MoltenVK, which in December 2026 has neither descriptor heaps nor mesh shaders (lavapipe,
  by contrast, has every extension the implementation needs since Mesa 26.2).
- **D is a better fit than HLSL/GLSL for the shader half.** The post's central language complaint
  is the lack of pointers; sparkles' D→SPIR-V path already passes buffer device addresses as typed
  pointers (dcompute's Vulkan ABI is "one SSBO of 64-bit buffer device addresses",
  [`dcompute.md`][sl-dcompute]), and one D struct can serve as both the CPU and GPU declaration —
  exactly the "same shared C/C++ header in both CPU and GPU side" the post asks for.
- **Missing pieces for a faithful port** are on the shader side: arrays of resources and bindless
  indexing (not yet in the shaders spec, [`resources.md`][sh-resources]), mesh/task stages
  (milestone M14, [`PLAN.md`][sh-plan]) and descriptor-heap SPIR-V; see the
  [implementation page][impl-sparkles] for how `VK_EXT_descriptor_heap`'s set/binding mapping
  avoids the last one.
- **Do not inherit the floor.** Treat descriptor heaps, unified image layouts, device-address
  commands and mesh shading as optional accelerations behind a core-Vulkan path, not as the
  baseline.

## Sources

- [Sebastian Aaltonen — _No Graphics API_ (16 December 2025)][blog]
- [sebbbi/NoGraphicsAPI — the implementation][impl-repo] · [implementation deep-dive][impl]
- [Vulkan-Docs at `a8b088a`: `xml/vk.xml`][vkxml] · [`ChangeLog.adoc`][vkdocs-changelog] · [`appendices/roadmap/Roadmap-2026.adoc`][vkdocs-roadmap]
- [`appendices/VK_EXT_descriptor_heap.adoc`][vkdocs-heap] · [`proposals/VK_EXT_descriptor_heap.adoc`][vkdocs-heap-proposal] · [`appendices/VK_KHR_unified_image_layouts.adoc`][vkdocs-unified] · [`appendices/VK_KHR_device_address_commands.adoc`][vkdocs-dac] · [`appendices/VK_KHR_shader_untyped_pointers.adoc`][vkdocs-untyped]
- [Khronos blog: Vulkan Roadmap 2026 and the new descriptor heap extension][kh-heap-blog]
- [Khronos blog: So long, image layouts][kh-layouts-blog] · [Khronos blog: `VK_EXT_descriptor_buffer`][kh-db-blog] · [Vulkan sample: buffer device address][vk-bda-sample]
- [Microsoft: `D3D12_INDIRECT_ARGUMENT_TYPE`][d3d12-indirect]
- [Faith Ekstrand — "Descriptors are hard" (2022)][gfxstrand-descriptors]
- Related: [RHI concepts][concepts] · [Vulkan wrappers: concepts][vk-concepts] · [Slang][sl-slang] · [dcompute][sl-dcompute]

<!-- References -->

[blog]: https://sebastianaaltonen.com/blog/no-graphics-api/
[impl]: ./implementation.md
[impl-binding]: ./implementation.md#binding-model
[impl-sync]: ./implementation.md#synchronization
[impl-present]: ./implementation.md#presentation-and-device-lifecycle
[impl-api]: ./implementation.md#api-surface-and-ergonomics
[impl-sparkles]: ./implementation.md#relevance-to-sparkles
[impl-repo]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
[impl-hw]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L97-L167
[s-floor]: #portability-and-hardware-floor
[s-factcheck]: #fact-check-of-the-hardware-and-api-claims
[s-sw]: #software-rasterizers-and-translation-layers
[s-reception]: #reception-critiques-and-follow-ups
[concepts]: ../concepts.md
[c-rhi]: ../concepts.md#render-hardware-interface-rhi
[c-tiers]: ../concepts.md#abstraction-tiers
[c-root]: ../concepts.md#root-arguments
[c-binding]: ../concepts.md#binding-models
[c-bindless]: ../concepts.md#bindless-and-descriptor-heaps
[c-pso]: ../concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-dynamic]: ../concepts.md#dynamic-state
[c-barriers]: ../concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ../concepts.md#image-layouts
[c-timeline]: ../concepts.md#timeline-semaphores
[c-transient]: ../concepts.md#transient-command-buffers
[c-passes]: ../concepts.md#render-passes-and-tile-based-gpus
[c-upload]: ../concepts.md#upload-paths-rebar-uma-staging
[c-loss]: ../concepts.md#device-loss
[c-baseline]: ../concepts.md#hardware-baseline
[vk-concepts]: ../../vulkan/concepts.md
[vk-syncval]: ../../vulkan/sync-validation.md
[sl-slang]: ../../shading-languages/slang.md
[sl-dcompute]: ../../shading-languages/dcompute.md
[sh-resources]: ../../../specs/shaders/resources.md
[sh-plan]: ../../../specs/shaders/PLAN.md
[vkxml]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/xml/vk.xml
[vkxml-bda]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/xml/vk.xml#L21290-L21323
[vkxml-db]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/xml/vk.xml#L26992
[vkxml-dgc]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/xml/vk.xml#L7449-L7452
[vkdocs-changelog]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/ChangeLog.adoc
[vkdocs-roadmap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/roadmap/Roadmap-2026.adoc
[vkdocs-heap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_descriptor_heap.adoc
[vkdocs-heap-proposal]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/proposals/VK_EXT_descriptor_heap.adoc
[vkdocs-unified]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_unified_image_layouts.adoc
[vkdocs-dac]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_device_address_commands.adoc
[vkdocs-untyped]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_shader_untyped_pointers.adoc
[kh-heap-blog]: https://www.khronos.org/blog/vulkan-introduces-roadmap-2026-and-new-descriptor-heap-extension
[kh-layouts-blog]: https://www.khronos.org/blog/so-long-image-layouts-simplifying-vulkan-synchronisation
[kh-db-blog]: https://www.khronos.org/blog/vk-ext-descriptor-buffer
[vk-bda-sample]: https://docs.vulkan.org/samples/latest/samples/extensions/buffer_device_address/README.html
[d3d12-indirect]: https://learn.microsoft.com/en-us/windows/win32/api/d3d12/ne-d3d12-d3d12_indirect_argument_type
[gfxstrand-descriptors]: https://www.gfxstrand.net/faith/blog/2022/08/descriptors-are-hard/
[mesa-features]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/docs/features.txt
[mesa-262]: https://docs.mesa3d.org/relnotes/26.2.0.html
[mvk-new]: https://github.com/KhronosGroup/MoltenVK/blob/5189f8de86ec365860f63bf1da736815cfaea5cd/Docs/Whats_New.md
[mvk-guide]: https://github.com/KhronosGroup/MoltenVK/blob/5189f8de86ec365860f63bf1da736815cfaea5cd/Docs/MoltenVK_Runtime_UserGuide.md
[mvk-mesh]: https://github.com/KhronosGroup/MoltenVK/pull/2842
[gpuinfo-heap]: https://vulkan.gpuinfo.org/displayextensiondetail.php?extension=VK_EXT_descriptor_heap
[kh-sigg26]: https://www.khronos.org/developers/linkto/state-of-vulkan-updates-tools-and-developer-resources-SIGG26-slides
[kh-simplify]: https://www.khronos.org/blog/simplifying-vulkan-one-subsystem-at-a-time
[nv-heap]: https://developer.nvidia.com/blog/streamlining-resource-binding-with-end-to-end-support-for-vulkan-descriptor-heaps/
[dx-blog]: https://devblogs.microsoft.com/directx/shader-model-6-9-retail-and-more/
[hn]: https://news.ycombinator.com/item?id=46293062
[bsky]: https://bsky.app/profile/sebaaltonen.bsky.social/post/3ma4swk7qlc2w
[sawicki]: https://bsky.app/profile/asawicki.info/post/3ma7s5bz2z22n
[blow]: https://x.com/Jonathan_Blow/status/2001028485410943228
[corsix]: https://www.corsix.org/content/thoughts-on-no-graphics-api
[remaley]: https://gamesbymason.com/blog/2026/vulkan/
[loon]: https://www.kevin-gibson.com/blog/writing-a-bindless-gpu-abstraction-layer/
[no-api]: https://github.com/UnNabbo/no_api
[no-gfx-api]: https://github.com/LeonardoTemperanza/no_gfx_api
[blog-index]: https://sebastianaaltonen.com/blog/
[mesa-radv-nu]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/src/amd/vulkan/radv_shader.c#L3013
[mesa-anv-nu]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/src/intel/vulkan/anv_shader_compile.c#L1672
[mesa-panvk-nu]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/src/panfrost/vulkan/panvk_vX_shader.c#L398-L427
[mesa-nvk-nu]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/src/nouveau/vulkan/nvk_shader.c
[mesa-ir3-nu]: https://gitlab.freedesktop.org/mesa/mesa/-/blob/47d7b9df4c11fa8d273c09da8f6cd37fa2484dc5/src/freedreno/ir3/ir3_compiler_nir.c#L103-L110
[gpuopen-waterfall]: https://gpuopen.com/learn/porting-detroit-2/
