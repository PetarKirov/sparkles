# NoGraphicsAPI — the implementation (C++)

Sebastian Aaltonen's C++20 library that turns the [_No Graphics API_][subject] proposal into a working layer over Vulkan 1.4 and Metal 4: GPU heaps with 64-bit pointers instead of buffer objects, application-owned descriptor heaps indexed by 32-bit slots, one root pointer per draw or dispatch, and resource-free barriers — at the price of a driver floor that, on 2026-12-11, excludes MoltenVK, every Android device and Windows RDNA 2 and Intel GPUs, and offers windows only on Win32 and Apple.

| Field             | Value                                                                                                                                                         |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C++20 (no exceptions, no RTTI, no standard library beyond `<initializer_list>`); shaders in [Slang][slang-doc]                                                |
| License           | MIT ([`LICENSE`][lic])                                                                                                                                        |
| Repository        | [sebbbi/NoGraphicsAPI][repo]                                                                                                                                  |
| Documentation     | [`README.md`][readme] · [`docs/`][docs-dir] (comparison, Vulkan, Metal, Slang, building, validation, driver issues)                                           |
| Key authors       | Sebastian Aaltonen (76 of 86 commits); Tarmo (7); three one-commit contributors                                                                               |
| Category          | `thin cross-API layer` ([tiers][c-tiers]) — near-1:1 to Vulkan 1.4 + extensions and Metal 4, explicit barriers, no tracking                                   |
| Backends          | Vulkan 1.4 (Windows windowed; Linux headless only) · Metal 4 (macOS, iOS, iPadOS 26+)                                                                         |
| Hardware floor    | Vulkan: `VK_EXT_descriptor_heap` + `VK_KHR_shader_untyped_pointers` + `VK_EXT_mesh_shader`, x86-64 + AVX2/FMA; Metal: Apple GPU family 7 (M1 / A14) on OS 26+ |
| Revision surveyed | [`ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89`][repo-sha] — 2026-10-19 ("Improve Metal 4 presentation and texture resource handling"); first commit 2026-09-04   |
| Size (counted)    | public header 835 lines; Vulkan backend 4,135; Metal backend 1,854; utility library ~3,900 incl. its tests (`wc -l`, below)                                   |

> [!NOTE]
> This page studies the **implementation**. The design it implements — the December 16, 2025
> blog post, its claims, and the reactions to it — is the [proposal deep-dive][subject]. Where the
> two differ, this page says which one changed and why, citing the repository's own
> [`docs/no-graphics-api-comparison.md`][cmp]. For Vulkan synchronization vocabulary see the
> [Vulkan wrappers tree][vk-concepts]; for shared RHI terms see [`../concepts.md`][concepts].

---

## Overview

### What it solves

The blog post argued that bindless GPUs no longer need buffer objects, descriptor sets, pipeline
layouts, vertex-input layouts, per-resource barriers or image layouts, and sketched a
~150-line C API without device creation, presentation or a shading language. Nine months
later the repository (first commit 2026-09-04, `git log --reverse`) answered the obvious
question — _can that model be built on shipping drivers?_ — for two native APIs. Its answer is
"yes, on the newest drivers": the Vulkan backend became possible only after Khronos shipped
[`VK_EXT_descriptor_heap`][kh-heap-blog] (spec 1.4.340, 2026-01-23) and
`VK_KHR_device_address_commands` (spec 1.4.346, 2026-03-13), both listed in the pinned
[Vulkan-Docs `ChangeLog.adoc`][vkdocs-changelog].

What the application sees ([`README.md` L20–L36][readme-what]):

- **Memory without buffer objects** — `create_gpu_heap()` returns one raw block with a CPU
  pointer and a GPU pointer; the application suballocates.
- **Typed GPU pointers** — `Vertex*`, `Material*` fields in structs shared verbatim between C++
  and Slang; vertex shaders fetch their own vertices.
- **Bindless textures and samplers** — the application owns the descriptor heaps and chooses
  the 32-bit indices.
- **Root arguments instead of binding tables** — every draw and dispatch takes one GPU pointer.
- **Barriers without resource lists** — stage + access masks, no image layouts.

### Design philosophy

The README frames the goal in one sentence ([`README.md` L8–L9][readme-goal]):

> _"The goal is to make GPU programming feel more like working with ordinary memory and data
> structures: GPU pointers for data, heap indices for textures, and one GPU pointer to the
> arguments of each draw or dispatch."_

The contributor rules in [`AGENTS.md`][agents] are unusually prescriptive and shape every file:

> _"Target one fixed feature set on the latest GPUs and drivers. Avoid optional feature flags,
> feature queries, and fallback paths."_ ([L4][agents-l4])

> _"Treat the library as a low-level, thin wrapper, not as a validation layer. Validate only
> inputs and state whose misuse could make the wrapper itself crash."_ ([L17][agents-l17])

Further rules: no hash maps or ordered maps ([L40][agents-l40]), no inheritance, virtual
functions or PIMPL, no `std::shared_ptr`, immediate resource destruction
([L21][agents-l21]), and a rule that CPU code never reads mapped GPU memory except for
explicit readback ([L54][agents-l54]). Two of the fixed-feature-set rules are already bent in
the shipping code: `VK_KHR_device_address_commands` and `VK_KHR_unified_image_layouts` are
optional with fallbacks ([README L127–L128][readme-vk]), because requiring them would have
excluded most drivers.

The relationship to the blog is spelled out in [`docs/no-graphics-api-comparison.md`][cmp],
whose ten-row table is the canonical diff; the [Contrast](#contrast-with-the-blog-proposal)
section below expands it.

---

## How it works

**Layout.** One public header, [`include/NoGraphicsAPI/NoGraphicsAPI.hpp`][hdr] (namespace
`gpu`, 835 lines), plus `span.hpp` (`Span`, `ByteSpan`), `types.h` (integer typedefs) and the
shader-side [`shader.slang`][shader-slang] (90 lines). Two backends: [`src/NoGraphicsAPI.cpp`][vk-src]
(Vulkan) and [`src/NoGraphicsAPIMetal.mm`][mtl-src] (Metal 4), selected by CMake per platform,
sharing [`src/BufferAddressMap.hpp`][bam]. An optional, separately packaged
`NoGraphicsAPIUtility` ([`utility/`][util-dir]) holds the policies the API refuses to own:
`BumpAllocator`, `HeapAllocator`, `TextureAllocator`, `UploadQueue`, `DeleteQueue`, shared
shader types and a math library.

```bash
wc -l include/NoGraphicsAPI/NoGraphicsAPI.hpp src/NoGraphicsAPI.cpp src/NoGraphicsAPIMetal.mm
#  835 include/NoGraphicsAPI/NoGraphicsAPI.hpp
# 4135 src/NoGraphicsAPI.cpp
# 1854 src/NoGraphicsAPIMetal.mm
grep -c 'noexcept;' include/NoGraphicsAPI/NoGraphicsAPI.hpp   # 65 function declarations
grep -c '^struct [A-Za-z0-9]*;' include/NoGraphicsAPI/NoGraphicsAPI.hpp   # 11 opaque handles
```

**Hello triangle.** The whole frame loop of [`examples/triangle/triangle.cpp`][ex-tri] (L41–L63):
a timeline semaphore paces two frames in flight, a command pool per frame is reset after its
timeline point retires, and the draw passes a null root because the shader carries its own
constants.

```cpp
TimelinePoint latest_completion{ .semaphore = create_timeline_semaphore(device) };
CommandPool* command_pools[] = {create_command_pool(device), create_command_pool(device)};

while (pump_example_window(window))
{
    if (latest_completion.value >= 2)
        wait_timeline({.semaphore = latest_completion.semaphore, .value = latest_completion.value - 1});
    CommandPool* command_pool = command_pools[latest_completion.value % 2];
    reset_command_pool(command_pool);
    CommandBuffer* commands = begin_commands(command_pool);
    const SwapchainFrame frame = acquire(commands);
    if (!frame.render_view)
        continue;
    begin_render_pass(commands, {
        .colors = { { .render_view = frame.render_view, .load = LoadOp::clear } },
    });
    bind_pso(commands, triangle_pso);
    draw(commands, {}, 3);
    end_render_pass(commands);
    end_commands(commands);
    latest_completion.value++;
    submit_and_present(device, {.commands = {commands}, .completion = latest_completion});
}
```

**A draw with data.** The cube example ([`examples/cube/cube.cpp`][ex-cube] L111–L222) is the
model in miniature: one CPU-visible `GpuHeap`, a `BumpAllocator` over it, vertex and index data
`memcpy`'d straight into mapped GPU memory, a per-frame root allocated from a frame range,
and the root's GPU address handed to the draw:

```cpp
const GpuCpuRange<CubeRootArguments> root = frame_data.allocate<CubeRootArguments>();
*root.cpu = {
    .vertices = vertex_allocation.gpu,
    .transform = projection * view * math::rotation_y(radians_per_frame * float(frame_index++)),
};
draw_indexed(commands, root.gpu, gpu_range(index_allocation), IndexType::uint16, cube_index_count);
```

The shader ([`examples/cube/cube.slang`][ex-cube-slang]) reads the same struct through
`GPU_ROOT` and follows the pointer:

```slang
GPU_ROOT(CubeRootArguments, root);

[shader("vertex")]
VertexOutput vertexMain(uint vertex_id : SV_VertexID)
{
    CubeVertex vertex = root.vertices[vertex_id];
    float4 clip_position = mul(root.transform, vertex.position);
    // ...
}

[shader("fragment")]
float4 fragmentMain(VertexOutput input) : SV_Target0
{
    Texture2D<float4> texture = gpu_texture<Texture2D<float4>>(0);
    SamplerState sampler = gpu_sampler(0);
    // ...
}
```

`CubeRootArguments` lives in [`cube_shared.h`][ex-cube-shared], included by both compilers; the
CPU side `static_assert`s its 80-byte size, with explicit padding after the 8-byte pointer
to reach the 16-byte alignment the root layout demands.

---

## Resources and memory

**No buffer objects.** The public type is `GpuHeap { GpuCpuRange<byte> range; const GpuHeapOwner* owner; }`
([header L75–L80][hdr-heap]); `create_gpu_heap(device, bytes, MemoryType)` takes one of
`cpu_visible`, `gpu_only`, `readback` ([L48–L53][hdr-memtype]). On Vulkan each heap is one
`VkBuffer` + one dedicated `VkDeviceMemory` created with every buffer usage at once
(`SHADER_DEVICE_ADDRESS | INDEX | INDIRECT | TRANSFER_SRC | TRANSFER_DST`) and mapped
persistently ([`allocate_gpu_heap`, L1249–L1287][vk-alloc]); its device address becomes the
`gpu` pointer. `cpu_visible` **requires** `DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT` memory —
ReBAR or UMA — and the device is rejected if none exists ([L1570–L1580][vk-inspect]).
`readback` prefers `HOST_CACHED`. There is no host-only or non-coherent fallback
([`vulkan-support.md` L50–L53][vks-heaps]).

**Who suballocates: the application.** "Application data has no backend suballocator"
([`vulkan-support.md` L64][vks-heaps]). The utility library provides a 16-byte
`BumpAllocator` (with an `allocate_atomic` for workers, [`bump_allocator.hpp`][u-bump]) and
a reusable `HeapAllocator` (offset-allocator style, `max_allocations` tokens,
[`heap_allocator.hpp`][u-heap]). Every returned pointer is 16-byte aligned. On a GPU without
ReBAR the CPU-visible heap is capped at the 256 MB BAR window, and the README tells such users
to "minimize CPU-visible data" and copy into `gpu_only` heaps ([L156–L158][readme-bar]).

**Textures stay objects, but placed.** Textures are opaque (`Texture*`) because tiling and
compression are vendor-private; their storage is a `TextureHeap` the application suballocates.
`get_texture_size_align()` reports a placement's requirements and
`DeviceCaps::texture_heap_alignment` a common granularity; `create_texture(device, desc, heap,
offset)` binds a `VkImage` into it ([header L734–L744][hdr-tex]). Device creation picks
exactly **one** GPU-only memory type for all textures ([`vulkan-support.md` L138–L153][vks-tex]),
which is why `SizeAlign` exposes no memory-type bits. Aliasing is just overlapping placements
with disjoint periods of use plus `initialize_texture()` (an `UNDEFINED → GENERAL` transition on
Vulkan, a no-op on Metal) after writes through another alias.

**Upload paths.** Two, both explicit. (1) Write directly through the CPU pointer of a
`cpu_visible` heap (ReBAR/UMA) — vertex, index, root and constant data in the examples never
touch a staging buffer. (2) `copy_memory` / `copy_memory_to_texture` /
`copy_texture_to_memory` take `GpuRange {gpu, size}` and record transfers; textures have no CPU
mapping at all. The utility `UploadQueue` ([`upload_queue.hpp`][u-upload]) is a fixed-capacity
staging ring with timeline-driven reclamation, a tile splitter for copy-queue granularity, and
an `upload_with_compute` hook for GPU-side decompression.

**The `BufferAddressMap` fallback.** Without `VK_KHR_device_address_commands`, Vulkan's index,
indirect and copy commands still need a `VkBuffer` + offset. The backend then registers every
heap in a fixed 64-entry table keyed by base address and resolves each `GpuRange` by binary
search, with a seqlock-style version counter so lookups take no mutex
([`BufferAddressMap.hpp`][bam]; [`vulkan-support.md` L59–L62][vks-heaps]). The consequences
leak into the public contract: "Command GPU ranges must lie within one GPU heap" and at most
64 live GPU heaps per device ([header L718–L720, L785][hdr-heap-limit]). Metal uses the same
table for copies.

---

## Binding model

**Root pointer, pushed.** Every `draw*`/`dispatch*` takes `const void* root` — a 16-byte-aligned
GPU address or `nullptr` ([header L818–L833][hdr-draw]). On Vulkan
`emit_root_pointer` issues one `vkCmdPushDataEXT` of **eight bytes**, the address itself
([L3736–L3746][vk-push]). The shader's `GPU_ROOT(Type, name)` declares a uniform buffer at
`binding 0` ([`shader.slang` L54–L56][ss-vk]); at pipeline creation every stage receives one
`VkDescriptorSetAndBindingMappingEXT` that maps that binding to
`VK_DESCRIPTOR_MAPPING_SOURCE_PUSH_ADDRESS_EXT` ([L3020–L3026][vk-map]). The root therefore
reaches the shader as a _uniform buffer backed by a pushed address_, not as a raw BDA load —
deliberately, so drivers keep their constant-buffer fast paths
([`vulkan-support.md` L187–L191][vks-root]):

> _"This preserves uniform-buffer access instead of physical-storage-buffer loads through a BDA
> pointer, allowing the driver to use its constant-buffer optimizations and prefetch paths."_

On Metal the root address goes into slot 0 of a Metal 4 `MTL4ArgumentTable` and is read in the
`constant` address space ([`metal-support.md` L54–L66][mtl-root]).

**One root for all stages.** The blog proposed separate vertex and pixel roots
(`gpuDrawIndexedInstanced(cb, vertexDataGpu, pixelDataGpu, …)`); the implementation shares one
root across all active graphics stages ([cmp L13, L45–L47][cmp-root]). The root layout follows
constant-buffer rules (16-byte vectors, `float4x4` rows, explicit padding), while pointed-to
data keeps C POD layout ([`slang.md` L184–L194][slang-layout]); a macOS-only script,
[`tools/check_root_layouts.py`][tool-layouts], cross-checks offsets between compiled C++,
SPIR-V reflection and the Metal compiler.

**Textures and samplers: two indexed heaps.** `TextureDescriptorHeap` and
`SamplerDescriptorHeap` are opaque objects with an application-chosen capacity; writes are CPU
calls — `write_texture_descriptor(heap, index, texture, sampled|storage, view_desc)`,
`write_sampler_descriptor(heap, index, SamplerDesc)`, plus range copies
([header L745–L757][hdr-desc]). On Vulkan each heap is a `GpuHeap` with
`VK_BUFFER_USAGE_DESCRIPTOR_HEAP_BIT_EXT` plus the driver's reserved range
([`allocate_descriptor_heap`, L1289–L1322][vk-alloc-desc]); writes go through
`vkWriteResourceDescriptorsEXT` straight from a `VkImageViewCreateInfo` — **no `VkImageView`
object is created for sampling** — into a cached CPU shadow array, then `memcpy` into the
mapped heap ([L2926–L2982][vk-write-desc]). `set_texture_descriptor_heap` /
`set_sampler_descriptor_heap` bind them with `vkCmdBindResourceHeapEXT` /
`vkCmdBindSamplerHeapEXT`. Shaders call `gpu_texture<T>(index)` / `gpu_sampler(index)`, which on
Vulkan lower to Slang's `getDescriptorFromHandle(DescriptorHandle<T>(uint2(index, 0)))` and so to
`SPV_EXT_descriptor_heap` ([`shader.slang` L58–L68][ss-vk]). On Metal the texture heap is an
`MTLTextureViewPool` and the shader forms a resource ID as `baseResourceID + index` — a
reinterpretation trick validated in Aaltonen's separate [`msl_heap`][msl-heap] experiment
([`metal-support.md` L38–L52][mtl-heap]).

**What the application cannot do.** Descriptor bytes stay private: "Arbitrary GPU writes or
copies of descriptor bytes are not part of this portable contract"
([`vulkan-support.md` L126–L127][vks-heap]). The blog's `gpuMalloc<GpuTextureDescriptor>` heap
in ordinary GPU memory — writable by compute shaders — is replaced by opaque heaps with CPU
write/copy calls, because Metal exposes no writable texture-descriptor bytes
([`metal-support.md` L45–L48][mtl-heap]). Samplers become indices into a sampler heap instead
of the blog's in-shader `Sampler sampler = {.minFilter = LINEAR, …}` values ([cmp L35–L37][cmp-desc]).

**What disappears.** No descriptor sets, pools, set layouts, pipeline layouts or push-constant
ranges anywhere: "Descriptor-heap pipelines use no `VkDescriptorSetLayout`, `VkDescriptorPool`,
`VkDescriptorSet` or `VkPipelineLayout`" ([cmp L105–L106][cmp-native]). Pipelines are created
with `VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT` and a null layout
([`vulkan-support.md` L183–L185][vks-root]).

---

## Pipelines and shaders

**PSO contents.** `GraphicsPSODesc` = vertex + optional fragment `ShaderStage`, up to eight
`ColorTargetDesc` (format, blend, write mask), depth/stencil formats and a
`RasterizationState` of cull mode and depth bias; `MeshPSODesc` swaps vertex for optional task +
mesh ([header L606–L634][hdr-pso]). There is no vertex-input layout (the Vulkan PSO gets an
empty `VkPipelineVertexInputStateCreateInfo`) and no binding layout. Dynamic on the command
buffer: viewport, scissor and the whole depth/stencil state (ten `VK_DYNAMIC_STATE_*` entries,
[L3132–L3147][vk-dyn]) — the blog's separate depth-stencil _object_ became plain dynamic state.

**Narrower than the blog, in places.** The Vulkan PSO hard-codes
`VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST`, `VK_POLYGON_MODE_FILL` and
`VK_SAMPLE_COUNT_1_BIT` ([L3087–L3107][vk-fixed]); the public descriptors have no topology,
sample-count, alpha-to-coverage or dual-source field, all of which the blog's `GpuRasterDesc`
kept. There is no MSAA, no line or point rendering, and no separate blend-state object.

**Shader language: Slang only.** One Slang source compiles to SPIR-V (`slangc -target spirv
-profile spirv_1_5 -fvk-use-c-layout -matrix-layout-row-major -capability spvDescriptorHeapEXT`)
and to Metal (`slangc -target metal`, then `xcrun metal -std=metal4.0`)
([`slang.md` L226–L243][slang-build]). Requirements are recent: Slang 2026.14.1+ and
SPIRV-Tools 2026.3+ for Vulkan, Slang 2026.18.2+ and Xcode 26+ for Metal. `ShaderStage` carries
precompiled bytes, an entry name and a threadgroup size (needed on Metal, ignored on Vulkan);
"There is no runtime shader compilation or SPIR-V translation" ([cmp L49–L51][cmp-pso]). The
library ships no shaders of its own.

**Pipeline caching: none.** `vkCreateGraphicsPipelines` and `vkCreateComputePipelines` are
called with `VK_NULL_HANDLE` as the cache ([L3185, L3243][vk-cache]); there is no
`VkPipelineCache`, no `VK_KHR_pipeline_binary` and no async compilation API. Shader modules are
inlined into pipeline creation via `maintenance5`.

**Reflection: none at runtime.** The shared C/Slang header _is_ the interface. The only
cross-check is the offline `check_root_layouts.py`.

**Static constants: not implemented.** The blog's `gpuCreateComputePipeline(shaderIR,
&constants)` — a C struct baked into the pipeline — is absent: "specialization constants alone
do not provide that common C-compatible interface" ([cmp L53–L56][cmp-pso]).

---

## Synchronization

**Resource-free barriers.** `barrier(commands, Stage before, Access before_access, Stage after,
Access after_access)` ([header L791][hdr-barrier]) records exactly one `VkMemoryBarrier2` in
`vkCmdPipelineBarrier2` ([`record_barrier`, L1401–L1416][vk-barrier]). The 12 `Stage` bits and
12 `Access` bits ([header L385–L428][hdr-stage]) map one-to-one onto synchronization2 flags
([L422–L461][vk-stagemap]); `Access::shader_read` expands to storage + sampled + uniform reads,
and `Access::descriptor_read` to the new `VK_ACCESS_2_RESOURCE_HEAP_READ_BIT_EXT |
VK_ACCESS_2_SAMPLER_HEAP_READ_BIT_EXT` — the implementation's version of the blog's
`HAZARD_DESCRIPTORS`. The blog's three hazard flags thus became access bits
(`indirect_read`, `descriptor_read`, `depth_stencil_*`), i.e. the user still names accesses, not
just stages.

**Image layouts: always `GENERAL`.** Every ordinary texture use is
`VK_IMAGE_LAYOUT_GENERAL`; `VK_KHR_unified_image_layouts`, when present, makes that efficient
rather than merely legal ([`vulkan-support.md` L199–L216][vks-barrier]). Two transitions remain,
both internal: `initialize_texture()` (`UNDEFINED → GENERAL`, [L2783–L2804][vk-init]) and the
swapchain's `GENERAL ↔ PRESENT_SRC_KHR`. On drivers **without** the extension, running every
render target in `GENERAL` is legal but may disable compression on some hardware — the README
flags the extension as "optional" and an optimization, and no measurement of the cost is
published.

**No split barriers.** The blog's `gpuSignalAfter`/`gpuWaitBefore` on 64-bit GPU-memory counters
was dropped: "Vulkan has no equivalent command with the proposed configurable atomic/comparison
operations" ([cmp L71–L72][cmp-sync]).

**Queues and timelines.** Device creation requests general, compute-only and copy-only queue
counts; queue indices are flat (general first). All resources use `VK_SHARING_MODE_CONCURRENT`
across the enabled families, so there are no queue-family ownership transfers
([`vulkan-support.md` L269–L278][vks-submit]). Every `submit` **must** signal a caller-owned
`TimelinePoint`; waits are timeline points covering all stages. Cross-queue hazards use waits;
`barrier` only orders work on one queue. Metal maps the same masks to
`barrierAfterStages:beforeQueueStages:visibilityOptions:` on Metal 4 encoders and timelines to
`MTLSharedEvent` ([`NoGraphicsAPIMetal.mm` L29–L43, L1483–L1495][mtl-barrier]).

**Render graph: none**, by design. Lifetime and reuse are the application's timeline
responsibility: "Poll or wait for the point that last used mutable upload data, readback
storage, a texture placement, indirect argument memory, or a descriptor slot before modifying or
recycling it" ([`vulkan-support.md` L290–L292][vks-submit]).

---

## Commands and submission

**Pools and one-shot buffers.** `create_command_pool(device, queue_index)` →
`begin_commands(pool)` → record → `end_commands` → `submit`; `reset_command_pool` only after
every submission from it completes, invalidating all its `CommandBuffer*` handles
([header L764–L774][hdr-cmd]). This is a step back towards Vulkan from the blog's
`gpuStartCommandRecording(queue)` with no pool object; the comparison lists "Reusable command
pools, one-shot buffers" as the design ([cmp L18][cmp-table]).

**Multithreaded recording.** One pool per worker per frame in flight; pools and
`(device, queue_index)` pairs are externally synchronized; "No internal queue, pool, or
device-wide locks are used" ([`vulkan-support.md` L284–L288][vks-submit]). Only the
`BufferAddressMap` and Metal residency updates serialize.

**Render passes.** `begin_render_pass(commands, RenderingDesc, flags)` maps to
`vkCmdBeginRendering`; there are no render-pass or framebuffer objects, only `RenderView`
handles for attachments. Each pass resets viewport/scissor to the full area and disables
depth/stencil; PSOs must be re-bound inside each pass. `RenderingFlags::suspending`/`resuming`
split one pass across command buffers (Metal 4 native suspend/resume)
([`vulkan-support.md` L227–L242][vks-render]). No barriers are implied by pass boundaries.

**Indirect and GPU-driven work.** `draw_indirect`, `draw_indexed_indirect`, `dispatch_indirect`,
`draw_meshlets_indirect` take `GpuRange` arguments and map to the new
`vkCmdDrawIndirect2KHR` / `vkCmdDispatchIndirect2KHR` / `vkCmdDrawMeshTasksIndirect2EXT`
(address-based, `VK_ADDRESS_COMMAND_FULLY_BOUND_BIT_KHR`), or to the classic buffer forms via
the address map ([L3913–L4023][vk-indirect]). GPU-written roots work — a compute pass can write
a root that a later draw consumes — but "GPU draw-count pointers, root arrays and per-stage root
strides remain outside the public interface" ([cmp L83][cmp-indirect]): the blog's
`gpuDrawIndexedInstancedIndirectMulti` with per-stage root strides and a GPU draw count is not
implemented, and the root pointer itself is always CPU-chosen.

**Mesh shading.** `draw_meshlets` / `draw_meshlets_indirect` with an optional task stage;
`VK_EXT_mesh_shader` is mandatory on Vulkan. On Metal, indirect mesh draws need Apple9
(A17 Pro / M3); M1/M2 get direct draws only ([`metal-support.md` L72–L77][mtl-mesh]).

**Async compute/copy.** Supported via the flat queue indices; the copy queue's
`minImageTransferGranularity` is surfaced as `DeviceCaps::copy_texture_granularity`.

---

## Presentation and device lifecycle

**WSI coverage is narrow.** "MoltenVK is intentionally unsupported, and Win32 is the only
presentation backend" ([`vulkan-support.md` L15–L17][vks-scope]). On every non-Windows Vulkan
platform `create_device` with a non-null window returns `Error::unsupported` before touching
the driver ([L1720–L1723][vk-nowin]); the README's "Linux currently supports headless use"
([L12][readme-l12]) is enforced in code. There is no Wayland, X11 or Android surface. On Apple,
`DeviceDesc::window` is a `CAMetalLayer*`.

**Swapchain.** `acquire(commands)` returns a `RenderView` + extent (empty while minimized);
`submit_and_present` always uses queue zero. The Vulkan path needs
`VK_KHR_swapchain_maintenance1` (or the EXT) for per-present fences, uses FIFO only
(`swapchain_present_mode`, [L45][vk-fifo]), supports HDR scRGB through
`VK_EXT_swapchain_colorspace` and runtime format switching via `set_swapchain_format`
([`vulkan-support.md` L301–L319][vks-present]). Device creation, acquire and present must stay
on the window's message-pump thread. Metal adds a Steam-overlay compatibility mode.

**Device loss: detected at creation, not handled after.** `Error::device_lost` exists, but
only initialization and resource creation return errors ([README L42–L46][readme-err]). Frame
operations go through `assert_vk`, which compiles to a no-op check in release builds — so a
`VK_ERROR_DEVICE_LOST` from `vkQueueSubmit2` or `vkWaitSemaphores` is silently ignored in
release ([L118–L122, L3527][vk-assert]); unexpected failures elsewhere `abort()` after an
optional thread-local error callback. There is no recovery path. This is consistent with the
AGENTS rule "Avoid error checking after initialization; normal code should not fail".

**Headless.** `DeviceDesc::window = nullptr` creates a headless device on any backend; this is
the only Linux mode and the mode most tests use.

---

## Portability and hardware floor

**Vulkan requirement set** ([`inspect_candidate`, L1520–L1650][vk-inspect]): API 1.4;
extensions `VK_EXT_descriptor_heap`, `VK_KHR_shader_untyped_pointers`, `VK_EXT_mesh_shader`
(+ `VK_KHR_swapchain` and swapchain maintenance when windowed); features including
`bufferDeviceAddress`, `timelineSemaphore`, `synchronization2`, `dynamicRendering`,
`maintenance4/5`, `scalarBlockLayout`, `shaderFloat16`, 16-bit storage and push constants,
`multiDrawIndirect`, formatless storage-image access, `samplerAnisotropy`, BC **or** ASTC LDR;
and a coherent `DEVICE_LOCAL | HOST_VISIBLE` memory type. Optional:
`VK_KHR_device_address_commands`, `VK_KHR_unified_image_layouts`. CPU side: x86-64 (or Apple
arm64) — `types.h` `#error`s on anything else ([L6–L11][types-h]), and utility math needs AVX2 +
FMA, so Linux on aarch64 and Android are excluded at compile time.

**Driver snapshot** (checked 2026-09-05, [README L134–L165][readme-hw]):

| Architecture                                  | Driver                   | Result                           |
| --------------------------------------------- | ------------------------ | -------------------------------- |
| AMD RDNA 2 (dGPU)                             | Windows Adrenalin 26.9.1 | Unsupported (no descriptor heap) |
| AMD RDNA 2 (iGPU)                             | Windows Adrenalin 26.9.1 | Unsupported                      |
| AMD RDNA 2 (Deck)                             | Linux Mesa RADV 26.2+    | Supported                        |
| AMD RDNA 3 / RDNA 4                           | Windows Adrenalin 26.9.1 | Supported                        |
| NVIDIA Turing → Blackwell (GTX 16, RTX 20–50) | Windows 616.64           | Supported (Turing: 256 MB BAR)   |
| NVIDIA Pascal                                 | —                        | Lacks required extensions        |
| Intel Arc (Windows)                           | checked report           | Lacks required extensions        |
| Intel (Linux)                                 | Mesa ANV 26.2+           | "expose the required extensions" |

Two things stand out. First, the blog's [min-spec list][subject-minspec] named RDNA 2 and Intel
Alchemist as sufficient _hardware_; on Windows drivers of September 2026 neither qualifies,
because the floor is now set by **driver extension support**, not silicon. Second, the
blog's mobile floor (Mali-G710, Adreno 650, PowerVR DXT) is absent entirely: no Android build
exists and no mobile driver report is listed. Apple coverage is M1/A14+ on OS 26
([README L99–L116][readme-hw]), tested on A18 Pro and M3 Max; "M1/M2 hardware execution remains
unverified" ([`metal-validation.md` L74–L78][mtl-val]).

**Feature querying.** Deliberately minimal: `DeviceCaps` reports queue counts, copy granularity,
texture-heap alignment, timestamp period, BC/ASTC support, 16-bit I/O and `indirect_mesh_draw`
([header L435–L454][hdr-caps]); `supports_texture_format(device, format, usage)` is the only
per-format query. Anything else missing fails device creation.

**Tile-based mobile GPUs.** No TBDR-specific API: no subpass/framebuffer-fetch, no
memoryless/transient attachments, load/store ops only. The Vulkan backend explicitly rejects
`LAZILY_ALLOCATED` memory types and Qualcomm tile-memory heaps
([`is_usable_memory_type`, L474–L490][vk-memtypes]). Apple GPUs (TBDR) are served through Metal.

**Software rasterizers and translation layers.** MoltenVK is "intentionally unsupported";
lavapipe, SwiftShader and WARP are not mentioned anywhere in the tree. Mesa 26.2 (2026-08-05)
gave lavapipe `VK_EXT_descriptor_heap`, `VK_KHR_shader_untyped_pointers` and
`VK_KHR_device_address_commands`, and it already had mesh shaders and unified image layouts, so
on paper the headless backend runs on a CPU rasterizer — **not tried here**. MoltenVK 1.4.2 and
KosmicKrisp have neither descriptor heaps nor mesh shaders. Per-driver details are in the
[proposal page's driver table][subject-sw].

---

## Tooling and validation

**No validation layer of its own** — the AGENTS rules forbid shadow state: "Data and parameters
passed directly from the user to Vulkan are the user's responsibility. Do not duplicate Vulkan
validation" ([L19–L20][agents-l17]). Debug builds enable `VK_EXT_debug_utils` and the Khronos
validation layer when installed; release builds compile out asserts (redefined to
`sizeof(static_cast<bool>(…))` so they still type-check, [L24–L27][vk-head]). Metal relies on
`MTL_DEBUG_LAYER` / `MTL_SHADER_VALIDATION`.

**Debug names and markers: none.** No public API names objects or opens debug regions; there is
no `vkSetDebugUtilsObjectNameEXT` wrapper. RenderDoc/PIX captures therefore show anonymous
`VkBuffer`s and pipelines. Capture replay of a pointer-based application also depends on the
tool reproducing GPU virtual addresses (Vulkan's capture-replay BDA features), which the backend
does not request — a gap relative to the blog's own [tooling argument][subject-tooling].
Whether RenderDoc supports `VK_EXT_descriptor_heap` at all was not verified here.

**Tests.** About 37 CTest targets (the Metal run counts 37) ([`tests/CMakeLists.txt`][tests-cmake]) cover CPU contracts
(allocators, address map, shader-type layouts, math) and GPU paths (root data, texture copy and
aliasing, queue families, multithreading, render continuation, presentation). Vulkan tests are
also built against a private `_buffer_commands` variant forcing the address-map fallback
([`building.md` L45–L46][building]). There is **no CI**: the repository has no workflow files,
and validation evidence is dated manual runs (Metal: "36 of 37 tests" on A18 Pro, 2026-10-18,
[`metal-validation.md` L74–L78][mtl-val]).

**Driver bugs found along the way** ([`known-driver-issues.md`][driver-issues]): on NVIDIA
617.14 an address-based texture upload/readback returns stale data despite a transfer barrier
(worked around in tests with a timeline wait), and concurrent copies on three queues
intermittently lose the device — reproduced with plain Vulkan 1.3 and no NoGraphicsAPI code
([`repro-queue-device-lost.md`][repro-dl]); on macOS 26.6.2, render-pass timestamps leave half
the counter entries unwritten. These are the kind of findings a brand-new extension path
attracts.

---

## Overhead

**No published measurements.** The repository contains no benchmark results; a root benchmark
existed and was removed (commit `5eb6fbc`, "Remove obsolete root benchmark"), and the docs say
only that UBO-vs-BDA root performance "depends on the GPU, driver and workload"
([`vulkan-support.md` L190–L191][vks-root]).

**Per-draw CPU cost, by construction.** A draw is `vkCmdPushDataEXT(8 bytes)` + `vkCmdDraw*`
(+ one index bind for indexed draws) — no descriptor allocation, no hashing, no state cache,
no barrier inference, no reference counting. With device-address commands, `GpuRange` passes
straight through; without them each indexed/indirect/copy command pays one binary search over
at most 64 entries. Root data costs a bump allocation and a struct write into mapped memory.

**Allocation.** Handle objects are created with `new` (`GpuHeapOwner`, `PSO`, `Device`), one
`VkDeviceMemory` per heap — fine because heaps are few and large; textures are placed, not
allocated. Submission reuses per-queue arrays grown with `realloc`.

---

## API surface and ergonomics

**Size.** 835 header lines (`wc -l include/NoGraphicsAPI/NoGraphicsAPI.hpp`), of which ~250
are the `Format` enum and its `constexpr` info table; 65 function declarations
(`grep -c 'noexcept;'`), 11 opaque handle types, 21 `enum class`es. That is roughly 5.5× the
blog's "150 lines", the growth being device creation, presentation, queues, timestamps, formats
and error reporting — none of which the blog specified.

**Style.** Free functions in namespace `gpu`, every one `noexcept`; opaque handle pointers
(`Device*`, `PSO*`, …) plus a few value aggregates (`GpuHeap`, `TextureHeap`) that the docs say
must be destroyed "exactly once" through one unchanged copy; descriptor structs with default
member initializers meant for C++20 designated initializers
(`{.window = w, .swapchain_format = …}`). No inheritance, virtuals or exceptions. Templates appear only in `Span<T>`,
`GpuCpuRange<T>` and the `gpu_range` helper.

**Binding from D.** Not a C ABI: names are C++-mangled in namespace `gpu`, structs use
`enum class` fields and default initializers, and `Span<T>` / `GpuCpuRange<T>` are templates
passed **by value** (an AGENTS rule, [L46][agents-l46]). D's `extern(C++, "gpu")` can declare
free functions, POD structs and even simple templates, and D's named struct initialization
mirrors designated initializers — so a direct binding is plausible but brittle (template
mangling, MSVC vs Itanium ABI). The robust route would be a ~65-function `extern "C"` shim. The
deeper obstacle for sparkles is not the CPU API but the shaders — see below.

---

## Contrast with the blog proposal

The repository's own comparison table ([cmp L8–L19][cmp-table]) plus a reading of the code give
this ledger:

| Blog proposal ([proposal page][subject])                                    | Implementation                                                                       | Why (source)                                                                                          |
| --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ | ----------------------------------------------------------------------------------------------------- |
| `gpuMalloc`/`gpuFree` per allocation, CUDA-style                            | `create_gpu_heap` blocks + application suballocators (utility)                       | Native APIs allocate per heap; per-allocation driver calls are slow; the address map caps heaps at 64 |
| `MEMORY_DEFAULT` (CPU-mapped), `MEMORY_GPU`, `MEMORY_READBACK`              | `cpu_visible`, `gpu_only`, `readback` — same three                                   | Direct match                                                                                          |
| Texture descriptors are 256-bit values in ordinary `gpuMalloc` memory       | Opaque `TextureDescriptorHeap`; CPU `write_`/`copy_` calls only                      | Metal exposes no writable descriptor bytes ([`metal-support.md` L45–L48][mtl-heap])                   |
| Samplers embedded as values in shaders                                      | Separate `SamplerDescriptorHeap` indexed by 32-bit slots                             | Native sampler heaps ([cmp L35–L37][cmp-desc])                                                        |
| Separate vertex and pixel root pointers                                     | One root shared by all stages                                                        | Simpler ABI; one push-address mapping ([cmp L45–L47][cmp-root])                                       |
| Static constants struct baked into the PSO                                  | Not implemented                                                                      | Specialization constants cannot carry a C struct ABI ([cmp L53–L56][cmp-pso])                         |
| Separate depth-stencil and blend state objects                              | Depth-stencil is dynamic command state; blend stays in the PSO                       | Native APIs compile blend into pipelines ([cmp L53–L54][cmp-pso])                                     |
| `GpuRasterDesc` with topology, sample count, alpha-to-coverage, dual-source | Triangle list, 1 sample, none of the three                                           | Not exposed (no rationale documented)                                                                 |
| `gpuBarrier(before, after, HAZARD_*)`                                       | `barrier(before, before_access, after, after_access)`                                | Maps to one `VkMemoryBarrier2`; hazard flags became access bits                                       |
| `gpuSignalAfter`/`gpuWaitBefore` on GPU-memory counters                     | Not implemented                                                                      | "Vulkan has no equivalent command" ([cmp L71–L72][cmp-sync])                                          |
| `gpuStartCommandRecording(queue)`, no pools                                 | Command pools + one-shot buffers                                                     | Native command allocators; pool reset is the reuse unit                                               |
| `gpuDrawIndexedInstancedIndirectMulti` with per-stage strides, GPU count    | Not implemented; root is CPU-chosen                                                  | Would need device-generated commands ([cmp L108–L110][cmp-native])                                    |
| No presentation, no device creation                                         | Win32 Vulkan swapchain, `CAMetalLayer`, HDR, format switching                        | "Presentation is outside the post" ([cmp L97–L99][cmp-tex])                                           |
| Shading language left to a follow-up post                                   | Slang, with a 90-line helper header                                                  | Only stock compiler that targets both SPIR-V descriptor heaps and Metal                               |
| Min spec: Turing, RDNA 2, Alchemist, M1, Mali-G710, Adreno 650, PowerVR DXT | Turing+, RDNA 3+ (RDNA 2 on Linux only), Intel on Linux only, M1+ — no mobile Vulkan | Driver extension support, 2026-09 snapshot ([README L134–L165][readme-hw])                            |

The implementation is therefore **more conservative than the post in exactly the places where
a native API has no equivalent** (GPU-memory split barriers, GPU-written descriptors, static
constants, multi-draw with per-stage strides) and **more complete where the post was silent**
(device creation, queues, presentation, timestamps, error reporting).

---

## Strengths

- **Proves the model on shipping drivers.** Pointer-based roots, application-owned heaps and
  resource-free barriers run unmodified on two native APIs from one Slang source, with no
  descriptor set, pipeline layout or vertex-input object anywhere.
- **Tiny per-draw CPU path**: an 8-byte push and the draw; no hashing, no tracking, no
  ref-counting.
- **Honest documentation of the gaps**: a dedicated comparison page, a dated driver table with
  gpuinfo links, standalone driver-bug repros that do not link the library.
- **Keeps the uniform-buffer fast path** for roots via `PUSH_ADDRESS` mapping instead of raw
  BDA loads — a performance-aware refinement of the blog.
- **Data sharing by header**: one C/Slang struct definition is the entire CPU↔GPU interface,
  checked by a layout tool.
- **Clean C++ surface**: free `noexcept` functions, designated-initializer descriptors, no
  inheritance — small enough to read in an afternoon.

## Weaknesses

- **Hardware/driver floor excludes most of the installed base on 2026-12-11**: Windows RDNA 2,
  Intel on Windows, Pascal and older, every Android device, MoltenVK and KosmicKrisp (see the
  [driver table][subject-sw]). Mesa lavapipe, RADV and ANV 26.2+ are the exceptions on Linux.
- **Linux is headless-only; presentation is Win32 or `CAMetalLayer` only.** No Wayland, X11 or
  Android WSI.
- **No device-loss handling** after initialization; release builds ignore submit/wait errors.
- **Feature gaps vs. the blog and vs. peers**: no MSAA, no topology choice, no ray tracing, no
  pipeline cache, no debug names, no split barriers, no GPU-driven root selection.
- **Correctness burden on the user**: lifetimes of heaps, roots, descriptor slots and texture
  placements are all timeline-managed by hand; a wrong barrier mask or a reused slot is a silent
  race (only validation layers catch it, and only on Vulkan).
- **Single-maintainer, CI-less project** (76 of 86 commits by the author), dependent on very
  recent Slang, SPIRV-Tools and Vulkan SDK versions.
- **Minor doc drift**: `vulkan-support.md` says texture creation "records its `UNDEFINED` to
  `GENERAL` transition in the supplied command buffer" (L285–L287) while the header and
  `metal-support.md` say creation records no commands and `initialize_texture` does it.

## Key design decisions and trade-offs

| Decision                                                      | Rationale                                                                | Trade-off                                                                          |
| ------------------------------------------------------------- | ------------------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| Require `VK_EXT_descriptor_heap` (no descriptor-set fallback) | Only path to layout-free pipelines and application-owned heaps on Vulkan | Excludes every driver shipped before 2026 and most Windows RDNA 2 / Intel drivers  |
| Root = one pushed 8-byte address mapped to a UBO binding      | Keeps constant-buffer prefetch paths; no root size limit                 | Root layout follows UBO rules (padding, 16-byte vectors), unlike pointed-to C data |
| Opaque descriptor heaps with CPU writes                       | Metal 4 has no writable descriptor bytes; keeps one portable contract    | Gives up the blog's GPU-written descriptors                                        |
| Heaps not mallocs; suballocation in an optional utility       | Matches native allocation granularity; policies stay out of the API      | 64-heap cap and "range within one heap" rule on the fallback path                  |
| `GENERAL` layout for every image                              | Removes layout tracking from the API                                     | Possibly slower on drivers without `VK_KHR_unified_image_layouts` (unmeasured)     |
| Global memory barriers only                                   | Hardware ignores resource identity (blog thesis); one `VkMemoryBarrier2` | Over-synchronizes on hardware that does care; users must still pick correct masks  |
| Slang as the only shading language                            | One stock compiler covers SPIR-V heaps and Metal 4 handles               | Couples users to Slang releases; no D/GLSL/HLSL path                               |
| No error returns for frame operations                         | Thin wrapper; "normal code should not fail"                              | Device loss and driver errors are invisible in release builds                      |
| Concurrent sharing across queue families                      | No ownership transfers in the API                                        | Possible compression/perf loss on hardware that prefers exclusive images           |
| Fixed baseline, minimal caps                                  | Simplicity; no permutations                                              | Cannot degrade gracefully; a missing feature is a failed `create_device`           |

## Relevance to sparkles

- **Borrow the data model, not the floor.** The root-pointer ABI and shared C/D struct headers
  fit sparkles well, and they need only Vulkan 1.2 buffer device address — not descriptor heaps.
  The one-root-per-draw idea can sit on core Vulkan via a push-constant-held address; the
  descriptor-heap path can be an optional backend. lavapipe (sparkles' headless CI driver)
  already supports it from Mesa 26.2; MoltenVK (sparkles' macOS path) does not.
- **The shader side is the real gap.** sparkles' D→SPIR-V path already passes pointers: the
  dcompute Vulkan ABI is "one SSBO of 64-bit buffer device addresses" and the pinned LLVM carries
  "buffer device addresses by module flag" ([`dcompute.md`][sl-dcompute];
  [toolchain `SHT1`][sh-toolchain]). Missing for an NGA-style port: (1) `SPV_EXT_descriptor_heap`
  / untyped-pointer heap access — LLVM's SPIR-V backend enables untyped pointers only for OpenCL
  ([`spirv-cross.md`][sl-spirv-cross]); (2) arrays of resources and bindless indexing, explicitly
  "not in this slice" of the shaders spec ([`resources.md`][sh-resources]); (3) task/mesh stages,
  milestone M14, blocked on the backend ([`PLAN.md`][sh-plan]). Point (1) can be sidestepped:
  `VK_EXT_descriptor_heap` maps ordinary set/binding-decorated resources — including arrays
  with a `heapArrayStride` — onto heap offsets at pipeline creation
  ([`descriptorheaps.adoc`][vkdocs-heaps]), which is exactly how NoGraphicsAPI maps its root.
- **Avoid**: hard-coding Win32 presentation, ignoring device loss, dropping debug names. sparkles
  already has `sparkles:wsi` for five window systems and needs lavapipe CI; a sparkles RHI must
  keep a core-Vulkan path for MoltenVK and Android.
- **Reuse ideas from `utility/`**: the fixed-capacity `UploadQueue` with timeline reclamation and
  the `DeleteQueue` (retire value + 128-byte inline callback) map naturally onto
  `sparkles:base` buffers and `@nogc` code.

## Sources

- [sebbbi/NoGraphicsAPI — repository at `ffd9f2a`][repo-sha] · [`README.md`][readme] · [`AGENTS.md`][agents]
- [`docs/no-graphics-api-comparison.md` — the implementation-vs-blog table][cmp]
- [`docs/vulkan-support.md`][vks] · [`docs/metal-support.md`][mtl] · [`docs/slang.md`][slang-md] · [`docs/building.md`][building]
- [`docs/metal-validation.md`][mtl-val] · [`docs/known-driver-issues.md`][driver-issues] · [`docs/repro-queue-device-lost.md`][repro-dl]
- [`include/NoGraphicsAPI/NoGraphicsAPI.hpp`][hdr] · [`include/NoGraphicsAPI/shader.slang`][shader-slang] · [`include/NoGraphicsAPI/types.h`][types-h]
- [`src/NoGraphicsAPI.cpp` (Vulkan)][vk-src] · [`src/NoGraphicsAPIMetal.mm`][mtl-src] · [`src/BufferAddressMap.hpp`][bam]
- [`utility/include/NoGraphicsAPIUtility/`: bump, heap, upload, delete][util-dir]
- [`examples/triangle/triangle.cpp`][ex-tri] · [`examples/cube/cube.cpp`][ex-cube] · [`examples/cube/cube.slang`][ex-cube-slang]
- [`sebbbi/msl_heap` — the Metal texture-pool indexing experiment][msl-heap]
- [Khronos: Vulkan Roadmap 2026 and the descriptor heap extension][kh-heap-blog]
- [Vulkan-Docs at `a8b088a`: `ChangeLog.adoc`][vkdocs-changelog] · [`chapters/descriptorheaps.adoc`][vkdocs-heaps]
- Related: [No Graphics API — the proposal][subject] · [RHI concepts][concepts] · [Vulkan wrappers: concepts][vk-concepts] · [Slang][sl-slang] · [dcompute][sl-dcompute]

<!-- References -->

[subject]: ./
[subject-minspec]: ./index.md#portability-and-hardware-floor
[subject-sw]: ./index.md#software-rasterizers-and-translation-layers
[subject-tooling]: ./index.md#tooling-and-validation
[concepts]: ../concepts.md
[c-tiers]: ../concepts.md#abstraction-tiers
[vk-concepts]: ../../vulkan/concepts.md
[sl-slang]: ../../shading-languages/slang.md
[sl-dcompute]: ../../shading-languages/dcompute.md
[sl-spirv-cross]: ../../shading-languages/spirv-cross.md
[sh-toolchain]: ../../../specs/shaders/toolchain.md
[sh-resources]: ../../../specs/shaders/resources.md
[sh-plan]: ../../../specs/shaders/PLAN.md
[slang-doc]: https://shader-slang.org/
[repo]: https://github.com/sebbbi/NoGraphicsAPI
[repo-sha]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
[lic]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/LICENSE
[readme]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md
[readme-goal]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L8-L9
[readme-l12]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L12
[readme-what]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L20-L36
[readme-err]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L42-L46
[readme-hw]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L97-L167
[readme-vk]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L118-L132
[readme-bar]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/README.md#L153-L158
[agents]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md
[agents-l4]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md#L4-L6
[agents-l17]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md#L17-L20
[agents-l21]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md#L21-L22
[agents-l40]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md#L40
[agents-l46]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md#L46
[agents-l54]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/AGENTS.md#L54-L55
[docs-dir]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs
[cmp]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md
[cmp-table]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L8-L19
[cmp-desc]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L29-L37
[cmp-root]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L41-L47
[cmp-pso]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L49-L56
[cmp-sync]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L60-L77
[cmp-indirect]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L79-L83
[cmp-tex]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L85-L99
[cmp-native]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/no-graphics-api-comparison.md#L101-L110
[vks]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md
[vks-scope]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L15-L17
[vks-heaps]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L48-L68
[vks-heap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L114-L136
[vks-tex]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L138-L169
[vks-root]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L171-L197
[vks-barrier]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L199-L216
[vks-render]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L218-L249
[vks-submit]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L264-L299
[vks-present]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/vulkan-support.md#L301-L319
[mtl]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/metal-support.md
[mtl-heap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/metal-support.md#L38-L52
[mtl-root]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/metal-support.md#L54-L70
[mtl-mesh]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/metal-support.md#L72-L80
[slang-md]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/slang.md
[slang-layout]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/slang.md#L184-L196
[slang-build]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/slang.md#L226-L256
[building]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/building.md
[mtl-val]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/metal-validation.md
[driver-issues]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/known-driver-issues.md
[repro-dl]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/docs/repro-queue-device-lost.md
[hdr]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp
[hdr-memtype]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L48-L53
[hdr-heap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L61-L87
[hdr-stage]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L385-L428
[hdr-caps]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L435-L454
[hdr-pso]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L606-L634
[hdr-heap-limit]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L718-L721
[hdr-tex]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L734-L744
[hdr-desc]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L745-L757
[hdr-cmd]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L764-L774
[hdr-barrier]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L785-L791
[hdr-draw]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L818-L833
[shader-slang]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/shader.slang
[ss-vk]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/shader.slang#L52-L70
[types-h]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/types.h#L6-L11
[vk-src]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp
[vk-head]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L24-L27
[vk-fifo]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L45
[vk-assert]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L112-L122
[vk-stagemap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L422-L461
[vk-memtypes]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L474-L490
[vk-alloc]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1249-L1287
[vk-alloc-desc]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1289-L1322
[vk-barrier]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1401-L1416
[vk-inspect]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1520-L1650
[vk-nowin]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L1714-L1723
[vk-init]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L2783-L2804
[vk-write-desc]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L2926-L2982
[vk-map]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L3020-L3026
[vk-fixed]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L3084-L3110
[vk-dyn]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L3132-L3147
[vk-cache]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L3185
[vk-push]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L3736-L3746
[vk-indirect]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPI.cpp#L3913-L4023
[mtl-src]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPIMetal.mm
[mtl-barrier]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/NoGraphicsAPIMetal.mm#L1483-L1495
[bam]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/src/BufferAddressMap.hpp
[util-dir]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/utility/include/NoGraphicsAPIUtility
[u-bump]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/utility/include/NoGraphicsAPIUtility/bump_allocator.hpp
[u-heap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/utility/include/NoGraphicsAPIUtility/heap_allocator.hpp
[u-upload]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/utility/include/NoGraphicsAPIUtility/upload_queue.hpp
[tests-cmake]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/tests/CMakeLists.txt
[tool-layouts]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/tools/check_root_layouts.py
[ex-tri]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/examples/triangle/triangle.cpp#L41-L63
[ex-cube]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/examples/cube/cube.cpp#L111-L222
[ex-cube-slang]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/examples/cube/cube.slang
[ex-cube-shared]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/examples/cube/cube_shared.h
[msl-heap]: https://github.com/sebbbi/msl_heap/tree/8f87186e7ba23d242128380a06e1c92d3517cac2
[kh-heap-blog]: https://www.khronos.org/blog/vulkan-introduces-roadmap-2026-and-new-descriptor-heap-extension
[vkdocs-changelog]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/ChangeLog.adoc
[vkdocs-heaps]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/chapters/descriptorheaps.adoc
