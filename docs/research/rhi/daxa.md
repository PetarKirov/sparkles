# Daxa (C++)

A Vulkan-only, modern-desktop-only GPU API whose resource model — one global descriptor set indexed by 64-bit generational IDs, buffer device addresses carried in push constants, no vertex buffers, no image layouts, global memory barriers — is the shipping design closest to [No Graphics API][nga] that still runs on stock Vulkan 1.3 drivers.

| Field               | Value                                                                                                                                                       |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language            | C++20; core exported as a C API (`include/daxa/c/*.h`) with a thin C++ layer                                                                                |
| License             | MIT ([`LICENSE`][license])                                                                                                                                  |
| Repository          | [Ipotrick/Daxa][repo]                                                                                                                                       |
| Documentation       | [docs.daxa.dev][docs] · [Bindless wiki][bindless-wiki] · [TaskGraph wiki][tg-wiki]                                                                          |
| Key authors         | Patrick Ahrens (`Ipotrick`, copyright holder per [`LICENSE`][license]) and contributors                                                                     |
| Category            | `bindless-first Vulkan layer` (see [abstraction tiers][c-tiers])                                                                                            |
| Backends            | Vulkan 1.3 only (`VK_API_VERSION_1_3`, [`impl_instance.cpp`][impl-instance])                                                                                |
| Hardware floor      | "NVIDIA: >=Turing, AMD: >=RDNA3, INTEL: >=Arc" ([`README.md`][readme]); enforced as a list of 33 required Vulkan features ([`impl_features.cpp`][features]) |
| Revision surveyed   | [`fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6`][tree] (November 21, 2026)                                                                                      |
| Vulkan-wrapper dive | [`../vulkan/cpp-daxa.md`][vk-daxa] — generational IDs, zombie lists, `TaskGraph` sync, error policy                                                         |

> [!NOTE]
> This page studies Daxa as an **API design** — how close its resource, binding and barrier
> model comes to [No Graphics API][nga] and what its C ABI offers a D binding. Daxa's
> Vulkan-wrapper mechanics (generational-ID slot pool, deferred destruction, `TaskGraph`'s
> access timelines, abort-on-error C++ policy) are covered in
> [the Vulkan-tree deep-dive][vk-daxa] and are only summarised here.

---

## Overview

### What it solves

Vulkan 1.0 was designed for hardware that needed descriptor-set layouts, per-resource barriers,
image layouts, and vertex-input state; Daxa's authors hold that desktop GPUs from 2018 onward
need none of these, and rebuild the API around what is left. Every buffer gets a device address,
every resource lives in one descriptor set the device owns, and the shader receives its inputs
through a push constant that holds IDs and pointers. The [triangle tutorial][tri-cpp] states the
consequence bluntly:

> _"The only way to send data to a shader in daxa is via push constants."_
> ([`tests/4_hello_daxa/2_triangle/main.cpp`][tri-cpp-182])

The result is an API in which the application never sees a `VkDescriptorSet`, a
`VkPipelineLayout`, a vertex-input description, a `VkBufferMemoryBarrier2`, or an image layout
other than "initialise" and "present".

### Design philosophy

The [`README.md`][readme] states the stance in four bullets, the first two of which define it:

> _"Strong modern GPU focus - no legacy hardware compromises"_
>
> _"Bindless by default – no descriptor management nor bindings"_

and the scope of the simplification:

> _"The simplifications and abstractions are done to specifically remove all those api details
> that no longer matter on modern hardware."_ ([`README.md`][readme])

The tutorial's justification for removing image layouts is the same argument
[Aaltonen's blog][nga-blog] makes ten months later at greater length:

> _"Vulkan image layouts are mostly a thing for mobile gpus and older AMD gpus. Modern gpus no
> longer care, so daxa abstracts layouts completely."_ ([`main.cpp`][tri-cpp-153])

Where NGA is a proposal for a _new native API_, Daxa is the same bet placed on _today's_ Vulkan:
it keeps Vulkan objects underneath (`VkBuffer`, `VkImage`, `VkPipeline`, one `VkDescriptorSet`)
and hides everything about them that the bet says is obsolete. That makes it the best available
evidence of what an NGA-shaped API costs and gains when it must be implemented on a 2022-era
driver stack.

---

## How it works

The public surface is two parallel header trees over one implementation:

| Layer       | Files                                                                                                           | Role                                                                                        |
| ----------- | --------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| C core      | [`include/daxa/c/*.h`][c-dir] (10 headers)                                                                      | `daxa_create_instance`, `daxa_dvc_*`, `daxa_cmd_*`, `daxa_swp_*`; opaque pointers + POD IDs |
| C++ core    | [`include/daxa/*.hpp`][cpp-dir] → [`src/cpp_wrapper.cpp`][cpp-wrapper]                                          | RAII handles, `std::optional` results, `RenderCommandRecorder` typestate                    |
| Shader side | [`daxa.inl`][inl], [`daxa.glsl`][glsl], [`daxa.slang`][slang]                                                   | Same struct declarations compiled as C++ host types or GLSL/Slang shader types              |
| Utilities   | [`utils/task_graph.hpp`][tg-hpp], [`utils/pipeline_manager.hpp`][pm-hpp], [`utils/mem.hpp`][mem-hpp] (C++ only) | Render graph, GLSL/Slang build system with hot reload, staging ring buffer                  |

The minimal draw is the [`2_triangle`][tri-dir] tutorial. One header is shared between host and
shader; `daxa_BufferPtr(T)` is a `daxa::types::DeviceAddress` on the host and a typed buffer
reference in GLSL (a native `Ptr<T>` in Slang, [`daxa.slang`][slang-ptr]):

```c
// tests/4_hello_daxa/2_triangle/shared.inl
#include <daxa/daxa.inl>
struct MyVertex { daxa_f32vec3 position; daxa_f32vec3 color; };
DAXA_DECL_BUFFER_PTR(MyVertex)               // shader: declare buffer_reference type
struct MyPushConstant { daxa_BufferPtr(MyVertex) vertices; };
```

```glsl
// tests/4_hello_daxa/2_triangle/main.glsl (vertex stage)
DAXA_DECL_PUSH_CONSTANT(MyPushConstant, push)
void main()
{
    MyVertex vert = deref_i(push.vertices, gl_VertexIndex);   // pointer + index, no vertex input
    gl_Position = daxa_f32vec4(vert.position, 1);
}
```

```cpp
// tests/4_hello_daxa/2_triangle/main.cpp (abridged)
daxa::BufferId vertex_buffer = device.create_buffer({
    .size = sizeof(MyVertex) * 3,
    .memory_flags = daxa::MemoryFlagBits::HOST_ACCESS_SEQUENTIAL_WRITE, // host-visible VRAM
});
MyVertex * v = device.buffer_host_address_as<MyVertex>(vertex_buffer).value();
// ... write v[0..2] directly, no staging copy ...
recorder.pipeline_image_barrier({.dst_access = daxa::AccessConsts::COLOR_ATTACHMENT_OUTPUT_READ_WRITE,
                                 .image = swapchain_image,
                                 .layout_operation = daxa::ImageLayoutOperation::TO_GENERAL});
auto render = std::move(recorder).begin_renderpass({/* one colour attachment, CLEAR */});
render.set_pipeline(*pipeline);
render.push_constant(MyPushConstant{.vertices = device.device_address(vertex_buffer).value()});
render.draw({.vertex_count = 3});
recorder = std::move(render).end_renderpass();
recorder.pipeline_image_barrier({.src_access = daxa::AccessConsts::COLOR_ATTACHMENT_OUTPUT_READ_WRITE,
                                 .image = swapchain_image,
                                 .layout_operation = daxa::ImageLayoutOperation::TO_PRESENT_SRC});
device.submit_commands({.command_lists = std::array{recorder.complete_current_commands()}, /* swapchain sems */});
```

Set against NGA's prototype (`gpuMalloc` → write through CPU pointer → `gpuDraw…(cb, root, …)`),
the shape is identical; the differences are that the allocation is a _buffer object_ whose
address is queried, and that the root data travels in push-constant bytes rather than behind a
pointer the application allocated.

---

## Resources and memory

**Buffers are typeless byte ranges with an address.** `daxa_BufferInfo` has exactly three fields
— `size`, `memory_flags`, `name` ([`gpu_resources.h`][c-gpures]) — and no usage flags: every
buffer is created with `SHADER_DEVICE_ADDRESS | STORAGE_BUFFER | INDEX_BUFFER | INDIRECT_BUFFER |
TRANSFER_SRC | TRANSFER_DST` (plus acceleration-structure usages when ray tracing is present),
hard-coded in `create_buffer_use_flags` ([`impl_device.cpp`][impl-device-usage]). This is the
closest stock Vulkan gets to NGA's "memory is memory" ([GPU pointers][c-bda]): a buffer can be
used for anything a pointer can.

**Allocation is Daxa's, through VMA.** `daxa_dvc_create_buffer` calls `vmaCreateBuffer` with
`VMA_MEMORY_USAGE_AUTO_PREFER_DEVICE` ([`impl_device.cpp`][impl-device-alloc]). The three memory
flags are VMA's: `NONE` (device-local), `HOST_ACCESS_SEQUENTIAL_WRITE` and `HOST_ACCESS_RANDOM`
([`types.h`][c-types]); either host flag adds `VMA_ALLOCATION_CREATE_MAPPED_BIT` and the mapping
is returned by `daxa_dvc_buffer_host_address` — persistent mapping, and on ReBAR/UMA systems
host-visible VRAM, the [upload path][c-upload] NGA makes the default. There is no CPU-cached
readback memory type distinct from `HOST_ACCESS_RANDOM`.

**Placement and aliasing are opt-in.** `daxa_dvc_create_memory` returns a `daxa_MemoryBlock`
from `VkMemoryRequirements`, and `daxa_dvc_create_buffer_from_memory_block` /
`create_image_from_block` / `create_tlas_from_memory_block` place resources at an offset
([`device.h`][c-device]). Acceleration structures can also be aliased into an existing buffer
(`daxa_dvc_create_tlas_from_buffer`). `TaskGraph` uses blocks to alias transient resources.

**Compared with NGA.** NGA's implementation hands out raw `GpuHeap`s "for application-side
suballocation" ([`NoGraphicsAPI.hpp`][nga-heap]) and has no buffer object at all; Daxa keeps a
`VkBuffer` per allocation and lets VMA suballocate. The practical difference is _who owns the
allocator_ and _what a pointer can span_: a Daxa address is valid within one buffer, while an NGA
pointer is valid within one heap the application carves up. Daxa also ships the reverse lookup
`daxa_dvc_buffer_device_address_to_buffer`, documented in C++ as "VERY SLOW … ONLY FOR DEBUGGING"
([`device.hpp`][device-hpp]) — a hint at the bookkeeping a pointer-first API gives up.

**Textures stay objects.** `daxa_ImageInfo` carries format, extent, mips, layers, samples and
usage flags; images are always concurrent across queue families and live in `GENERAL` layout.
Host-side image upload uses `VK_EXT_host_image_copy` when present (`daxa_dvc_copy_memory_to_image`,
an _implicit_ feature `DAXA_IMPLICIT_FEATURE_FLAG_HOST_IMAGE_COPY` at this revision — not
mandatory, [`device.h`][c-device]); otherwise uploads go through a staging buffer and
`daxa_cmd_copy_buffer_to_image`. NGA likewise keeps textures as placed objects, so the two agree
here.

## Binding model

Daxa is a [bindless][c-bindless] layer with no user-visible [binding model][c-binding] at all.

**One device-owned descriptor set.** At device creation Daxa builds a single
update-after-bind, partially-bound descriptor set — named "mega descriptor set" in the debug
labels — with fixed bindings ([`impl_gpu_resources.cpp`][impl-gpures-set], binding numbers in
[`daxa.inl`][inl]):

| Binding | Contents                                           | Shader access                                       |
| ------- | -------------------------------------------------- | --------------------------------------------------- |
| 0       | storage buffers, one per `BufferId` slot           | `daxa::buffers[]` (rarely used; BDA preferred)      |
| 1       | storage images, one per `ImageViewId` slot         | `daxa_image2D(id)`, `RWTexture2D<T>::get(id)`       |
| 2       | sampled images, one per `ImageViewId` slot         | `daxa_texture2D(id)`, `Texture2D<T>::get(id)`       |
| 3       | samplers, one per `SamplerId` slot                 | `daxa_sampler(id)`                                  |
| 4       | one storage buffer of `u64` device addresses       | `BufferId.device_address()` ([`daxa.slang`][slang]) |
| 5       | acceleration structures (when ray tracing enabled) | `acceleration_structures[]`                         |

Creating a resource writes its descriptor into its slot; destroying it (after the zombie delay)
frees the slot. Capacities are fixed at device creation by `daxa_DeviceInfo2`
(`max_allowed_buffers = 10000`, `max_allowed_images = 10000`, `max_allowed_samplers = 400` by
default, [`device.h`][c-device-info]) and validated against the device's descriptor limits.

**IDs, not indices.** A `daxa_BufferId`/`ImageViewId`/`SamplerId` is 64 bits: a 20-bit slot
index and a 44-bit version ([`core.h`][c-core]). Shaders mask out the index
(`DAXA_ID_INDEX_MASK & value`); the version exists for host-side use-after-free detection. NGA
uses a bare 32-bit index into an application-owned heap. Daxa added a 32-bit
`daxa_ImageViewIndex` for compactness in shader structs ([`daxa.slang`][slang-index]), which
narrows the gap.

**Push constants are the root.** Daxa pre-creates 33 pipeline layouts — the mega set plus push
constant ranges of 0, 4, … 128 bytes (`DAXA_MAX_PUSH_CONSTANT_BYTE_SIZE = 128`,
[`core.h`][c-core-push]) — and a pipeline picks one by its `push_constant_size`
([`impl_pipeline.cpp`][impl-pipeline]). Every push is `VK_SHADER_STAGE_ALL`. The convention is
that the push-constant struct holds IDs and `daxa_BufferPtr`s, so the shader's first load is
through a pointer — Daxa's version of [root arguments][c-root]. `TaskGraph` extends the
convention: a task's attachment IDs and pointers are serialised into an `AttachmentShaderBlob`
the user embeds in the push constant with `DAXA_TH_BLOB` ([`task_graph_types.hpp`][tg-types]).

**Compared with NGA.** The two differ in exactly one place, and it is the one NGA argues
hardest for:

| Aspect               | Daxa                                                                                     | NGA (blog + implementation)                                                             |
| -------------------- | ---------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| Root input           | ≤ 128 B push constant, copied into the command buffer                                    | one 16-byte-aligned GPU pointer to application memory, no size limit                    |
| Descriptor storage   | Daxa-owned descriptor set, one slot per created resource                                 | application-owned descriptor heaps, written by index ([`NoGraphicsAPI.hpp`][nga-dheap]) |
| Handle in shader     | 64-bit ID (20-bit index) or 32-bit `ImageViewIndex`                                      | 32-bit index                                                                            |
| Heap switching       | impossible — one set per device                                                          | `set_texture_descriptor_heap` per command buffer                                        |
| Type split           | storage images, sampled images, samplers in separate arrays                              | texture descriptors + sampler descriptors                                               |
| Non-uniform indexing | Slang accessors always wrap `NonUniformResourceIndex` ([`daxa.slang`][slang-nonuniform]) | user marks `NonUniformResourceIndex` where needed                                       |

Daxa's 128-byte root covers the common case without an extra allocation per draw, but it
cannot hold an arbitrarily large root struct, and per-draw roots for indirect multi-draw must
still be fetched through a pointer the shader indexes by `gl_DrawID` — which is what NGA makes
the only mechanism. The always-non-uniform Slang accessor is the conservative choice the NGA
blog's [hardware discussion][c-bindless] predicts: correct on AMD/ARM/Intel, slightly costlier
where the index is actually uniform.

## Pipelines and shaders

**PSO contents.** `daxa_RasterPipelineInfo` ([`pipeline.h`][c-pipeline]) holds optional vertex,
tessellation, task, mesh and fragment `daxa_ShaderInfo`s (SPIR-V plus entry point and optional
required subgroup size), up to eight colour attachments each with format and optional blend,
optional depth test, rasterizer state (topology, polygon mode, cull, winding, depth bias,
conservative and line rasterisation), and `push_constant_size`. **There is no vertex-input
state**: every raster pipeline is created with zero bindings and zero attributes
([`impl_pipeline.cpp`][impl-pipeline-vi]); vertices come through pointers, as in NGA. The index
buffer survives (`daxa_cmd_set_index_buffer`), again matching NGA.

**Dynamic state.** Viewport, scissor and depth bias are always dynamic; rasterisation sample
count is dynamic when `VK_EXT_extended_dynamic_state3` is present
([`impl_pipeline.cpp`][impl-pipeline-dyn]). Depth-stencil, blend and topology are baked — NGA
moves depth-stencil to a separate dynamic object, Daxa does not ([dynamic state][c-dynamic]).
Daxa therefore inherits the [PSO explosion][c-pso] for depth/blend permutations, mitigated only
by the absence of layout and vertex-format permutations.

**No pipeline cache.** Daxa never creates a `VkPipelineCache`; `pipeline_cache_uuid` is reported
in `daxa_DeviceProperties` but unused by the core. The `PipelineManager` utility caches _SPIR-V_
(`spirv_cache_folder`) and recompiles changed shaders with `reload_all()`/`reload_all_parallel()`
([`pipeline_manager.hpp`][pm-hpp]), relying on the driver's own cache for ISA.

**Shader languages.** The core takes SPIR-V. `PipelineManager` compiles GLSL (glslang) and Slang
(built only when the respective CMake options are on), resolving `#include`s and the
`daxa.glsl`/`daxa.slang` prelude. The shared-header trick is preprocessor-driven: `daxa.inl`
selects host or shader definitions by language macro ([`daxa.inl`][inl]). Its C branch is guarded
by `#if defined(_STDC_)` ([`daxa.inl`][inl-18]) — not the standard `__STDC__` — so a C compiler
falls through to the Slang branch; in practice the shared headers serve C++, GLSL and Slang only.
Reflection is not used: the push-constant layout is whatever the shared struct says, under
GLSL's `scalar` block layout (`layout(push_constant, scalar)`, [`daxa.glsl`][glsl-push]).

## Synchronization

Daxa has two layers; the core one is the part comparable to NGA.

**Core: global barriers plus two layout operations.** `daxa_BarrierInfo` is a pair of
`daxa_Access` values — a `VkPipelineStageFlags2` and a `VkAccessFlags2` — with no resource
([`sync.h`][c-sync]). Every predefined access constant uses only `VK_ACCESS_2_MEMORY_READ_BIT`
and/or `VK_ACCESS_2_MEMORY_WRITE_BIT`, so a barrier is effectively _stage mask + read/write_. It
lowers to a `VkMemoryBarrier2`; the C API has no buffer barrier at all. `daxa_ImageBarrierInfo`
adds an image and a `daxa_ImageLayoutOperation` of `NONE`, `TO_GENERAL` (from `UNDEFINED`) or
`TO_PRESENT_SRC` ([`impl_command_recorder.cpp`][impl-cmd-layout]). Successive barriers are
coalesced into one `vkCmdPipelineBarrier2` at the next non-barrier command.

This is NGA's barrier almost verbatim. NGA's implementation declares
`barrier(CommandBuffer*, Stage before, Access before_access, Stage after, Access after_access)`
([`NoGraphicsAPI.hpp`][nga-barrier]) and `initialize_texture` for first-use metadata
([`NoGraphicsAPI.hpp`][nga-init]) — Daxa's `TO_GENERAL`. See [global barriers][c-barriers] and
[image layouts][c-layouts].

**Split barriers** are Vulkan events (`daxa_cmd_signal_event`/`wait_events`), not NGA's
"signal a 64-bit value in GPU memory" proposal. **CPU sync** is
[timeline semaphores][c-timeline] (`daxa_TimelineSemaphore`), plus a per-queue internal timeline
that numbers every submit; `daxa_dvc_wait_on_submit` waits for a `(queue, submit index)` pair.

**`TaskGraph`** ([`task_graph.hpp`][tg-hpp]) is an optional C++ [render graph][c-graphs] that
derives barriers, cross-queue semaphores, transient aliasing and swapchain sync from declared
attachments; its mechanics are in [the Vulkan-tree dive][vk-daxa-sync]. One of its flags is
direct evidence against an unqualified reading of NGA's barrier thesis:

> _"AMD gpus of the generations RDNA3 and RDNA4 have hardware bugs that make image barriers
> still useful for cache flushes. This boolean makes task graph insert image barriers for image
> sync instead of global barriers to help the drivers out."_ —
> `amd_rdna3_4_image_barrier_fix`, **default `true`** ([`task_graph.hpp`][tg-amd])

The maintainers do not name the bug, and this survey could not verify it independently; but a
bindless-first project that removed layouts by fiat still found it needed per-image barriers on
RDNA3/4 by default.

## Commands and submission

**Transient recorders.** `daxa_dvc_create_command_recorder` returns a recorder for one queue
type; `daxa_cmd_complete_current_commands` yields a `daxa_ExecutableCommandList` that is
submitted once with `daxa_dvc_submit_commands` ([`command_recorder.h`][c-cmd]). Command pools
are pooled per queue family inside the device and recycled behind the zombie timeline — the
user never resets a pool. This matches NGA's [transient command buffers][c-transient] more
closely than NGA's own implementation, which exposes `create_command_pool`/`reset_command_pool`
([`NoGraphicsAPI.hpp`][nga-pool]).

**Threading.** `Device` is internally synchronized; each `CommandRecorder` is externally
synchronized but movable across threads, so parallel recording is one recorder per thread.

**Render passes** are dynamic rendering only (`daxa_cmd_begin_renderpass` with up to eight
colour attachments, optional depth/stencil, load/store ops and resolve). The C++ API moves the
recorder into a `RenderCommandRecorder` so draws outside a pass do not compile; the C API checks
at run time ("Checks for command types against queue type only performed in c++ api!!",
[`command_recorder.h`][c-cmd]).

**Indirect and GPU-driven work.** `draw_indirect`, `draw_indirect_count`,
`draw_mesh_tasks[_indirect[_count]]`, `dispatch_indirect` and `trace_rays_indirect`. Indirect
arguments are addressed by `(BufferId, offset)` rather than a raw pointer, except
`trace_rays_indirect`, which takes a device address. There is no per-draw root in indirect
draws: shaders index a pointer array by draw ID, the workaround NGA's
`draw_indexed_indirect(…, root, …, stride)` formalises.

**Queues.** One main queue, up to four compute and two transfer queues
(`DAXA_MAX_COMPUTE_QUEUE_COUNT`, `DAXA_MAX_TRANSFER_QUEUE_COUNT`, [`device.h`][c-device]).
Resources are `VK_SHARING_MODE_CONCURRENT` across all used families, so no ownership transfers.

## Presentation and device lifecycle

**Swapchain.** `daxa_SwapchainInfo` takes a `daxa_NativeWindowInfo` union of Win32 (`hwnd`),
Xlib (`window`) and Wayland (`display`, `surface`, size) — **no Metal/`CAMetalLayer`, Android or
XCB variant** at this revision ([`swapchain.h`][c-swapchain]). The swapchain owns frames-in-flight
(`max_allowed_frames_in_flight`), acquire/present binary semaphores and a GPU timeline;
`acquire_next_image` blocks until a frame slot is free. `VK_KHR_present_wait` is an implicit
feature (`PRESENT_WAIT`), and `daxa_swp_current_present_id` exposes present IDs.

**Device loss.** `DAXA_RESULT_ERROR_DEVICE_LOST` exists and is returned from timeline queries,
including a workaround: _"AMD RDNA4 drivers sometimes return 0xFF.. instead of returning device
lost"_ ([`impl_device.cpp`][impl-device-lost]). There is no recovery API; the C++ wrapper aborts
on unexpected results ([Vulkan-tree dive][vk-daxa-err]).

**Headless.** A device needs no surface (`SWAPCHAIN` is an implicit, optional feature), so
compute-only and offscreen use work. Whether lavapipe satisfies the required-feature list
(wide lines, tessellation, variable pointers, multisample storage images, update-after-bind for
all descriptor types) was **not verified** for this survey.

## Portability and hardware floor

Daxa is the narrowest subject in the survey: one backend, one API version, desktop GPUs only.

- **Required features** ([`impl_features.cpp`][features]): buffer device address, descriptor
  indexing with update-after-bind and partially-bound for images and buffers, runtime descriptor
  arrays, dynamic rendering, synchronization2, timeline semaphores, scalar block layout,
  subgroup size control, `shaderInt64`, variable pointers, `fragmentStoresAndAtomics`,
  read/write-without-format storage images, `tessellationShader`, `wideLines`,
  `fillModeNonSolid`, `multiDrawIndirect`, `imageCubeArray`, `independentBlend`, and more. A
  device missing any of them is reported via `daxa_DeviceProperties.missing_required_feature`.
- **Capability query.** Everything else is an _implicit_ feature (mesh shaders, ray tracing
  pipeline/query/position fetch/invocation reorder, `VK_EXT_host_image_copy`, dynamic state 3,
  64-bit atomics, float16/int8/int16, present wait, cooperative vectors — 20 flags) enabled
  automatically when present, or an _explicit_ one (capture-replay, Vulkan memory model,
  robustness2) the user must request ([`device.h`][c-device]).
- **Stated floor vs NGA's.** README: Turing / RDNA3 / Arc. The NGA blog's min-spec (from an unverified summary of its "Min spec hardware" section)
  list is Turing / RDNA2 / Alchemist / M1 / Mali-G710 / Adreno 650. Daxa's AMD floor is one
  generation higher than NGA's, and it makes no claim for Apple or mobile.
- **Tile-based mobile GPUs.** Not targeted. No subpass/framebuffer-fetch path, no Android
  surface, and `GENERAL`-layout-everywhere forgoes the attachment-layout hints some tilers use
  ([render passes and tilers][c-tiled]).
- **macOS.** No Metal surface type, and `wideLines`/`tessellationShader` requirements make
  MoltenVK an unlikely fit; not attempted here.
- **Software rasterisers.** Not documented; see the headless note above.

## Tooling and validation

- **Own validation.** The C++ layer validates queue types, render-pass typestate and ID
  validity; `TaskGraph` validates attachment declarations with descriptive messages under
  `DAXA_VALIDATION` ([Vulkan-tree dive][vk-daxa-err]).
- **Debug names everywhere.** Every create-info carries a `daxa_SmallString name` (63 chars,
  `DAXA_SMALL_STRING_CAPACITY`) forwarded to `VK_EXT_debug_utils`; command labels wrap tasks.
- **RenderDoc/Nsight.** Daxa is plain Vulkan underneath, so captures work; BDA capture-replay
  (`BUFFER_DEVICE_ADDRESS_CAPTURE_REPLAY`) is an explicit feature **enabled by default** in
  `DAXA_DEFAULT_DEVICE_INFO_2` ([`device.h`][c-device-info]) — the fixed-address replay NGA's
  blog lists as a tooling requirement for pointer-based APIs.
- **Memory report.** `daxa_dvc_device_memory_report` lists every buffer, image, AS and block with
  its size (debug-only cost).
- **`TaskGraph` UI.** An in-app graph debugger ([`impl_task_graph_ui.cpp`][tg-ui]).

## Overhead

No per-draw CPU benchmark is published. The structural costs, read from the source:

- **Per draw**: one `vkCmdPushConstants` of ≤ 128 B, the draw itself, and a barrier flush check.
  The descriptor set is bound once per pipeline bind (`vkCmdBindDescriptorSets` in
  `daxa_cmd_set_*_pipeline`, [`impl_command_recorder.cpp`][impl-cmd-bind]). No hashing, no
  state tracking, no descriptor writes.
- **Per resource**: a mutexed slot allocation, a descriptor write, a VMA allocation, and one BDA
  table write; destruction defers through the zombie lists.
- **ID checks**: every command that names a `BufferId`/`ImageId` validates it against the slot
  table (an atomic load), which a raw-pointer API like NGA's does not pay.
- **`TaskGraph`**: front-loaded at `complete()`; the 3.5 release claims roughly 2× faster
  record/execute (see [the Vulkan-tree dive][vk-daxa-overhead]).

## API surface and ergonomics

Measured with `wc -l` at the surveyed revision:

| Surface                                                          | Lines | Command                                                                      |
| ---------------------------------------------------------------- | ----: | ---------------------------------------------------------------------------- |
| C API (`include/daxa/c/*.h`, 10 files)                           | 2,797 | `wc -l include/daxa/c/*.h`                                                   |
| C++ API (`include/daxa/*.hpp`)                                   | 4,325 | `wc -l include/daxa/*.hpp`                                                   |
| Shader preludes (`daxa.inl` + `daxa.glsl` + `daxa.slang`)        |   901 | `wc -l include/daxa/daxa.inl include/daxa/daxa.glsl include/daxa/daxa.slang` |
| Utilities (`include/daxa/utils/*.hpp`, `*.inl`)                  | 2,720 | `wc -l include/daxa/utils/*.hpp include/daxa/utils/*.inl`                    |
| of which `TaskGraph` (`task_graph.hpp` + `task_graph_types.hpp`) | 2,195 | `wc -l include/daxa/utils/task_graph*.hpp`                                   |
| NGA implementation header, for scale (`NoGraphicsAPI.hpp`)       |   835 | `wc -l include/NoGraphicsAPI/NoGraphicsAPI.hpp` (in its clone)               |

Of the C API, 758 lines are `device.h`, about 110 of which are a `daxa_DeviceLimits` mirror of
`VkPhysicalDeviceLimits`; `sync.h` is mostly 70 predefined `daxa_Access` constants.

**Handle model.** Two kinds: opaque, reference-counted pointers for objects
(`daxa_Device`, `daxa_CommandRecorder`, pipelines, semaphores — `typedef struct daxa_ImplX *`,
with `*_inc_refcnt`/`*_dec_refcnt`), and plain 64-bit POD IDs for resources
(`typedef struct { uint64_t value; } daxa_BufferId;`, [`core.h`][c-core]).

**Binding Daxa from D.**

- _Good_: the C API is real C — `extern "C"`, opaque pointers, POD structs, `static const`
  default-info objects (`DAXA_DEFAULT_BUFFER_INFO`, …) that D can mirror as `enum` initialisers.
  Results are `daxa_Result` codes, so a D wrapper can map them to `Expected` instead of
  inheriting the C++ layer's `std::abort`.
- _Friction_: the C headers expose Vulkan types directly (`VkFormat`, `VkExtent3D`,
  `VkPipelineStageFlags2`, `VkSurfaceFormatKHR`, `VmaAllocation`), so a binding needs Vulkan
  headers too — fine for sparkles, which already has [`sparkles:vulkan`][sparkles-vulkan]. The
  `daxa_Optional(T)`, `daxa_FixedList(T, N)`, `daxa_Variant(U)` and `daxa_SpanToConst(T)` macros
  expand to anonymous structs ([`types.h`][c-types]); each use is a distinct type, which ImportC
  handles but a hand-written binding must name.
- _Gaps_: **`TaskGraph`, `PipelineManager`, the staging ring buffer and the ImGui/FSR utilities
  have no C API** — they are C++ classes only. A D user of the C core gets the bindless device,
  barriers and swapchain, but must rebuild the render graph and shader manager.
- _Shared headers_: the host/shader struct sharing (`daxa.inl`) has no D branch (and its C
  branch is mis-guarded, above); a D project would mirror the push-constant structs by hand or
  generate them — which a D-shaders-to-SPIR-V pipeline like sparkles' can do from one source.
- _Test coverage of the C API_ is thin: the only C example creates an instance and a device and
  exits ([`0_c_api/main.c`][c-example]).

## Strengths

- **Proof that most of NGA runs on today's Vulkan**: typeless addressable buffers, no vertex
  input, one global descriptor table, stage-mask barriers, two layout operations, transient
  command lists — all shipping on Vulkan 1.3 drivers since 2022–2025.
- **Zero per-draw binding cost**: one descriptor-set bind per pipeline, ≤ 128 B push per draw,
  no descriptor writes in the frame loop.
- **Host-side safety NGA lacks**: generational IDs catch use-after-free on the CPU, and deferred
  destruction removes per-resource fence bookkeeping.
- **One struct, two languages**: `daxa.inl` makes the push-constant layout a single artifact for
  C++ and GLSL/Slang; Slang gets native `Ptr<T>`.
- **A real C ABI** under the C++ sugar, with integer result codes — bindable from D without C++
  interop.
- **Pragmatic about hardware bugs**: the RDNA3/4 image-barrier fix and the RDNA4 device-lost
  workaround are flags in plain sight rather than silent behaviour.

## Weaknesses

- **Vulkan-only, desktop-only, Turing/RDNA3/Arc-only**: no Metal, no D3D12, no mobile, no
  Android or macOS surface; RDNA2 and older Intel/AMD iGPUs are out.
- **Daxa owns the descriptor table**: one fixed-capacity set per device, sized at creation, no
  application-managed heaps or heap switching — the opposite of NGA's "descriptors are memory
  you own".
- **Root data is capped at 128 B** and copied into the command stream; large or per-draw roots
  need a user-built pointer indirection.
- **Buffers, not pointers**: every allocation is a `VkBuffer` with its own address range; there is
  no `malloc`-style heap and the address→buffer reverse lookup is debug-only.
- **Depth/blend still in the PSO**, so the PSO permutation problem is reduced but not removed;
  no `VkPipelineCache` integration.
- **The best parts are C++-only**: `TaskGraph` and `PipelineManager` have no C API.
- **Vendor-bug flags contradict the "modern GPUs don't care" premise** on RDNA3/4, and the
  maintainers' explanation is a one-line comment.

## Key design decisions and trade-offs

| Decision                                                           | Rationale                                                                 | Trade-off                                                                                     |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------- |
| One device-owned update-after-bind descriptor set                  | "no descriptor management nor bindings"; bound once per pipeline          | Fixed capacity at device creation; app cannot own or switch descriptor heaps as in NGA        |
| Every buffer gets all usages + BDA; no usage flags in `BufferInfo` | A buffer is just addressable memory, usable for anything                  | Forgoes driver optimisations keyed on usage; still one `VkBuffer` per allocation              |
| Push constants (≤ 128 B, `VK_SHADER_STAGE_ALL`) as the only root   | Native Vulkan fast path, no per-draw allocation                           | Size cap; per-draw roots in indirect draws need a pointer array, which NGA makes primary      |
| No vertex-input state; vertices fetched through pointers           | Removes vertex-format PSO permutations; matches mesh-shader-era practice  | Loses fixed-function vertex fetch on hardware where it is faster (not measured by Daxa)       |
| Barriers are stage + memory read/write only; layouts are `GENERAL` | "Modern gpus no longer care"; removes the largest sync-bug class          | RDNA3/4 needed `amd_rdna3_4_image_barrier_fix`; tile-based GPUs lose layout hints             |
| 64-bit generational IDs instead of raw indices/pointers            | Host-side validity checks; deferred destruction keyed on IDs              | Wider shader handles; a per-command atomic validity check; GPU-side staleness still unchecked |
| Vulkan 1.3 only, 33 required features                              | Every feature the design leans on is guaranteed; no fallbacks to maintain | No Metal/D3D12/mobile; lavapipe/MoltenVK suitability unverified                               |
| C core with C++ wrapper; utilities C++-only                        | Stable ABI for the core; ergonomic C++ for the graph and shader manager   | Non-C++ users get the device but not `TaskGraph` or `PipelineManager`                         |

## Relevance to sparkles

Daxa is the strongest evidence that an NGA-shaped D RHI can be built **on Vulkan alone, today**,
which is sparkles' situation ([`libs/vulkan`][sparkles-vulkan], MoltenVK on macOS, lavapipe in
CI). Borrow: typeless addressable buffers with no usage flags; no vertex-input state; a
stage-mask-only barrier with a single "initialise" layout operation; transient command
recorders whose pools the device recycles; a C-shaped core with result codes; and one shared
struct definition for host and shader — which sparkles can do better than Daxa's preprocessor
because its shaders are D ([`libs/shaders`][sparkles-shaders]) and the struct is literally the
same type. Avoid: a device-owned fixed-capacity descriptor set (prefer NGA's application-owned
heaps, which also map to `VK_EXT_descriptor_buffer`/descriptor heaps later); a 128-byte root cap
as the only root path; and Daxa's required-feature list, several entries of which
(`wideLines`, `tessellationShader`) sparkles does not need and MoltenVK/mobile cannot promise.
Keep a per-image barrier escape hatch: Daxa's RDNA3/4 flag shows the "global barriers only"
ideal needs one.

---

## Sources

- [Ipotrick/Daxa at `fbfb358`][tree] · [`README.md`][readme] · [`LICENSE`][license]
- [docs.daxa.dev][docs] · [Bindless wiki][bindless-wiki] · [TaskGraph wiki][tg-wiki]
- [`include/daxa/c/core.h` — ID layout, push-constant limit, opaque handles][c-core]
- [`include/daxa/c/device.h` — `daxa_DeviceInfo2`, features, memory blocks, BDA, queues][c-device]
- [`include/daxa/c/gpu_resources.h` — `daxa_BufferInfo`, `daxa_ImageInfo`][c-gpures]
- [`include/daxa/c/sync.h` — `daxa_Access`, `daxa_BarrierInfo`, layout operations][c-sync]
- [`include/daxa/c/command_recorder.h` — command set, push constants, render passes][c-cmd]
- [`include/daxa/c/pipeline.h` — raster/compute/RT pipeline info][c-pipeline]
- [`include/daxa/c/swapchain.h` — native window union][c-swapchain]
- [`include/daxa/c/types.h` — memory flags, `daxa_Optional` and friends][c-types]
- [`include/daxa/daxa.inl`][inl] · [`daxa.glsl`][glsl] · [`daxa.slang`][slang] — shared host/shader preludes
- [`include/daxa/utils/task_graph.hpp` — `TaskGraphInfo`, RDNA3/4 barrier flag][tg-hpp]
- [`include/daxa/utils/pipeline_manager.hpp` — GLSL/Slang build, SPIR-V cache, hot reload][pm-hpp]
- [`src/impl_gpu_resources.cpp` — the mega descriptor set and 33 pipeline layouts][impl-gpures-set]
- [`src/impl_device.cpp` — buffer usage flags, VMA allocation, RDNA4 device-lost workaround][impl-device-usage]
- [`src/impl_pipeline.cpp` — empty vertex input, dynamic state][impl-pipeline-vi]
- [`src/impl_command_recorder.cpp` — barrier lowering, descriptor-set bind][impl-cmd-layout]
- [`src/impl_features.cpp` — required Vulkan features][features]
- [`tests/4_hello_daxa/2_triangle/` — bindless triangle tutorial][tri-dir] · [`0_c_api/main.c`][c-example]
- [sebbbi/NoGraphicsAPI `NoGraphicsAPI.hpp` at `ffd9f2a`][nga-hpp] — comparison points
- [Sebastian Aaltonen, "No Graphics API" (December 16, 2025)][nga-blog]
- Related: [Daxa as a Vulkan wrapper][vk-daxa] · [No Graphics API][nga] · [NGA implementation][nga-impl] · [blade][blade] · [Wicked Engine][wicked] · [NRI][nri] · [Concepts][concepts] · [Comparison][comparison] · [Slang][slang-lang] · [GLSL][glsl-lang]

<!-- References -->

[repo]: https://github.com/Ipotrick/Daxa
[tree]: https://github.com/Ipotrick/Daxa/tree/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6
[readme]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/README.md
[license]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/LICENSE
[docs]: https://docs.daxa.dev/
[tg-wiki]: https://docs.daxa.dev/wiki/taskgraph-bottom-up/
[bindless-wiki]: https://docs.daxa.dev/wiki/buffers-images-acceleration-structures/#bindless-access
[c-dir]: https://github.com/Ipotrick/Daxa/tree/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c
[cpp-dir]: https://github.com/Ipotrick/Daxa/tree/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa
[c-core]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/core.h#L25-L67
[c-core-push]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/core.h#L231-L233
[c-device]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/device.h
[c-device-info]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/device.h#L315-L334
[c-gpures]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/gpu_resources.h
[c-sync]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/sync.h#L7-L114
[c-cmd]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/command_recorder.h
[c-pipeline]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/pipeline.h
[c-swapchain]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/swapchain.h#L8-L53
[c-types]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/c/types.h
[c-example]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/tests/4_hello_daxa/0_c_api/main.c
[cpp-wrapper]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/cpp_wrapper.cpp
[device-hpp]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/device.hpp
[inl]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.inl
[inl-18]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.inl#L18-L32
[glsl]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.glsl
[glsl-push]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.glsl#L264-L273
[slang]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.slang
[slang-index]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.slang#L122-L134
[slang-nonuniform]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.slang#L240-L247
[slang-ptr]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/daxa.slang#L303-L304
[tg-hpp]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/utils/task_graph.hpp
[tg-amd]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/utils/task_graph.hpp#L81-L83
[tg-types]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/utils/task_graph_types.hpp#L1125-L1150
[tg-ui]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/utils/impl_task_graph_ui.cpp
[pm-hpp]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/utils/pipeline_manager.hpp
[mem-hpp]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/include/daxa/utils/mem.hpp
[impl-instance]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_instance.cpp#L96
[impl-device-usage]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_device.cpp#L60-L75
[impl-device-alloc]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_device.cpp#L190-L225
[impl-device-lost]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_device.cpp#L115-L128
[impl-gpures-set]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_gpu_resources.cpp#L170-L340
[impl-pipeline]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_pipeline.cpp#L106
[impl-pipeline-vi]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_pipeline.cpp#L106-L115
[impl-pipeline-dyn]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_pipeline.cpp#L270-L285
[impl-cmd-layout]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_command_recorder.cpp#L34-L62
[impl-cmd-bind]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_command_recorder.cpp#L631-L720
[features]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/src/impl_features.cpp#L235-L267
[tri-dir]: https://github.com/Ipotrick/Daxa/tree/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/tests/4_hello_daxa/2_triangle
[tri-cpp]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/tests/4_hello_daxa/2_triangle/main.cpp
[tri-cpp-153]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/tests/4_hello_daxa/2_triangle/main.cpp#L150-L163
[tri-cpp-182]: https://github.com/Ipotrick/Daxa/blob/fbfb358c7b416aeb33769a29e4a8dc1bdebb20d6/tests/4_hello_daxa/2_triangle/main.cpp#L182-L186
[nga-hpp]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp
[nga-heap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L718-L721
[nga-dheap]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L745-L757
[nga-pool]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L764-L773
[nga-init]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L778-L783
[nga-barrier]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L791
[nga-blog]: https://sebastianaaltonen.com/blog/no-graphics-api/
[nga]: ./no-graphics-api/index.md
[nga-impl]: ./no-graphics-api/implementation.md
[blade]: ./blade.md
[wicked]: ./wicked-engine.md
[nri]: ./nri.md
[concepts]: ./concepts.md
[comparison]: ./comparison.md
[c-tiers]: ./concepts.md#abstraction-tiers
[c-bda]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-root]: ./concepts.md#root-arguments
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-dynamic]: ./concepts.md#dynamic-state
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ./concepts.md#image-layouts
[c-graphs]: ./concepts.md#render-graphs
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-tiled]: ./concepts.md#render-passes-and-tile-based-gpus
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[vk-daxa]: ../vulkan/cpp-daxa.md
[vk-daxa-sync]: ../vulkan/cpp-daxa.md#synchronization-safety
[vk-daxa-err]: ../vulkan/cpp-daxa.md#error-handling--validation-integration
[vk-daxa-overhead]: ../vulkan/cpp-daxa.md#overhead--escape-hatches
[slang-lang]: ../shading-languages/slang.md
[glsl-lang]: ../shading-languages/glsl.md
[sparkles-vulkan]: ./sparkles-baseline.md
[sparkles-shaders]: ./sparkles-baseline.md
