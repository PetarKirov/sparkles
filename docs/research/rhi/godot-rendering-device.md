# Godot `RenderingDevice` (C++)

Godot 4's engine [RHI][concept-rhi]: an API-agnostic `RenderingDevice` that validates, tracks and reorders work through an automatic acyclic command graph, over a thin, Vulkan-shaped `RenderingDeviceDriver` interface implemented for Vulkan, Direct3D 12 and Metal.

| Field             | Value                                                                                                                                                                                                                                                          |
| ----------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C++ (engine-internal; scripted through Godot's `ClassDB`, reachable from GDExtension)                                                                                                                                                                          |
| License           | MIT                                                                                                                                                                                                                                                            |
| Repository        | [godotengine/godot][repo] — `servers/rendering/rendering_device*.{h,cpp}`, `drivers/{vulkan,d3d12,metal}/`                                                                                                                                                     |
| Documentation     | [`RenderingDevice` class reference][class-rd] · [Internal rendering architecture][arch-doc] · [Reducing stutter from pipeline compilations][pipeline-doc]                                                                                                      |
| Key authors       | Juan Linietsky (`reduz`, original `RenderingDevice`), Pedro J. Estébanez (`RandomShaper`, the driver split and D3D12), Darío (`DarioSamo`, the command graph, ubershaders, transfer queues), Stuart Carnie (`stuartcarnie`, Metal), Clay John (rendering lead) |
| Category          | `engine RHI` (see [abstraction tiers][concept-tiers])                                                                                                                                                                                                          |
| Backends          | Vulkan, Direct3D 12, Metal (Metal 3 path; an `MTL4` command buffer is forward-declared). OpenGL ES 3 / WebGL 2 is a separate "Compatibility" renderer that does not use `RenderingDevice`. No WebGPU driver in the tree.                                       |
| Hardware floor    | Vulkan instance down to `VK_API_VERSION_1_0` with `VkRenderPass` (no dynamic rendering, no descriptor indexing required); D3D12 feature level 11_0; Metal `GPUFamilyApple1`+ (Apple Silicon macOS, iOS). See [Portability](#portability-and-hardware-floor).   |
| Revision surveyed | [`8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4`][repo-sha] (2026-11-25, `4.8-beta`)                                                                                                                                                                                |

> [!NOTE]
> The local clone is a sparse, depth-1 checkout; every path below was read with
> `git show <sha>:<path>` and verified with `git cat-file -e`. Line anchors refer to
> that revision.

---

## Overview

### What it solves

Godot 4 replaced Godot 3's GLES renderers with renderers ("Forward+" and "Mobile", collectively `renderer_rd`) written against one low-level abstraction, `RenderingDevice` (`RD`). Until late 2023 each backend was a full subclass (`RenderingDeviceVulkan`, then a D3D12 one), and most of their code was the same bookkeeping. [PR #83452][pr-83452] (merged 2023-12-20) split it in two: a single, non-virtual `RenderingDevice` holding everything API-agnostic — resource ownership by `RID`, validation, staging uploads, uniform-set caching, frame pacing, and later the command graph — over a pure-virtual `RenderingDeviceDriver` (`RDD`) per API. From the PR description:

> _"This PR keeps a single, non-abstract `RenderingDevice` with all those API-agnostic elements and moves all the API-specific parts to a thin wrapper around the driver"_ — [PR #83452][pr-83452]

[PR #87340][pr-87340] (2024-02-12) finished moving the remaining backend logic down. The D3D12 driver ([PR #70315][pr-70315], 2023-12-12) and the Metal driver ([PR #88199][pr-88199], 2024-08-21) are implemented against `RDD`, and the rendering team credited the split with saving _"thousands of lines of duplicate code which will make porting to new platforms easier"_ ([Rendering priorities, January 2024][priorities-2024-01]).

Two later layers address the two costs every explicit-API engine pays: barriers and pipeline compilation.

- **Barriers** — [PR #84976][pr-84976] (Godot 4.3, merged 2024-01-09) added `RenderingDeviceGraph`, an automatically built acyclic graph of every recorded command, which reorders work and emits grouped barriers and layout transitions. The renderer never writes a barrier.
- **Pipelines** — [PR #90400][pr-90400] (Godot 4.4, merged 2024-10-03) added ubershaders (specialization constants read from push constants), background specialized-pipeline compilation, load-time pipeline precompilation and dedicated transfer queues. This is Godot's answer to the [PSO explosion][concept-pso].

### Design philosophy

The driver interface opens with a list of design principles ([`rendering_device_driver.h` L32-L46][rdd-principles]):

> _"Very little validation is done, and normally only in dev or debug builds."_ /
> _"Certain enums/constants/structs follow Vulkan values/layout. That makes things easier for RDDVulkan (it asserts compatibility)."_ /
> _"We try to back opaque ids with the native ones or memory addresses."_ /
> _"If a driver needs some higher-level information (the kind of info RenderingDevice keeps), it shall store a copy of what it needs. There's no backwards communication from the driver to query data from RenderingDevice."_

So the split is deliberate: **`RD` is the safe, tracked, user-facing layer; `RDD` is a thin, unvalidated, Vulkan-shaped layer**. The public class reference describes `RD` as _"an abstraction for working with modern low-level graphics APIs such as Vulkan"_ that is _"much lower-level"_ than `RenderingServer` ([class reference][class-rd]). Unlike [NGA][nga] it is not trying to be thinner than Vulkan: Vulkan's object model (render passes, framebuffers, descriptor sets, image layouts, pipeline barriers) is the common vocabulary, and D3D12 and Metal translate it.

---

## How it works

| Layer             | Files (at the pinned SHA)                                                                                                                                   | Role                                                                                        |
| ----------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| Public device     | [`rendering_device.h`][rd-h] (2,091 lines) / `rendering_device.cpp` (10,559)                                                                                | `RID`-owned resources, validation, staging, draw/compute lists, frames, pipeline cache file |
| Shared vocabulary | [`rendering_device_commons.h`][rdc-h] (1,179)                                                                                                               | Enums and state structs (`DataFormat`, `PipelineRasterizationState`, `UniformType`, …)      |
| Command graph     | [`rendering_device_graph.h`][graph-h] (968) / [`rendering_device_graph.cpp`][graph-cpp] (2,885)                                                             | Records commands, derives dependencies, topologically sorts, groups barriers                |
| Driver interface  | [`rendering_device_driver.h`][rdd-h] (973; 153 `virtual` declarations)                                                                                      | The per-API contract (`RDD`)                                                                |
| Context driver    | [`rendering_context_driver.h`][rcd-h]                                                                                                                       | Instance/adapter enumeration and surfaces (WSI)                                             |
| Shader containers | [`rendering_shader_container.h`][rsc-h] + `drivers/*/rendering_shader_container_*.cpp`                                                                      | SPIR-V + reflection → per-API binary blobs (SPIR-V, DXIL, MSL)                              |
| Backends          | [`rendering_device_driver_vulkan.cpp`][vk-cpp] (7,605), [`…_d3d12.cpp`][d3d12-cpp] (6,700), [`…_metal.cpp`][mtl-cpp] (3,084) + `metal3_objects.cpp` (2,078) | API implementations                                                                         |

Line counts come from `git -C ~/code/repos/cpp/godot show 8f2e46bc…:<path> | wc -l`.

Every `RD` call validates, translates `RID`s to `RDD` ids, and **records into the graph instead of a command buffer**. At the end of a frame (or on `submit()` for a local device) the graph is sorted and replayed into real `RDD` command buffers. A real compute dispatch from the renderer, [`copy_effects.cpp` L400-L450][copy-effects] (abridged):

```cpp
// servers/rendering/renderer_rd/effects/copy_effects.cpp — CopyEffects::copy_to_rect (abridged)
RD::Uniform u_source_rd_texture(RD::UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, 0,
        Vector<RID>({ default_sampler, p_source_rd_texture }));
RD::Uniform u_dest_texture(RD::UNIFORM_TYPE_IMAGE, 0, p_dest_texture);

RID shader = copy.shader.version_get_shader(copy.shader_version, mode);

RD::ComputeListID compute_list = RD::get_singleton()->compute_list_begin();
RD::get_singleton()->compute_list_bind_compute_pipeline(compute_list, copy.pipelines[mode].get_rid());
RD::get_singleton()->compute_list_bind_uniform_set(compute_list,
        uniform_set_cache->get_cache(shader, 0, u_source_rd_texture), 0);
RD::get_singleton()->compute_list_bind_uniform_set(compute_list,
        uniform_set_cache->get_cache(shader, 3, u_dest_texture), 3);
RD::get_singleton()->compute_list_set_push_constant(compute_list, &copy.push_constant, sizeof(CopyPushConstant));
RD::get_singleton()->compute_list_dispatch_threads(compute_list, p_rect.size.width, p_rect.size.height, 1);
RD::get_singleton()->compute_list_end();
```

There is no barrier, no layout, no command buffer and no queue in this code: the graph derives all of them from the uniform types (`UNIFORM_TYPE_IMAGE` is a storage-image write, the sampled texture a read).

---

## Resources and memory

- **Typed objects, engine-owned memory.** `RD` exposes `buffer_create`/`storage_buffer_create`/`uniform_buffer_create`/`vertex_buffer_create` and `texture_create`/`texture_create_shared`/`texture_create_shared_from_slice` (views). Allocation lives in the driver: Vulkan uses [VMA][vma] (`vmaCreateAllocator` in [`rendering_device_driver_vulkan.cpp`][vk-cpp]), D3D12 uses D3D12MA (`godot_d3d12ma.h`), Metal has its own `metal_allocator.cpp`. There is no user-visible heap, placement or aliasing API.
- **Three memory classes.** `RDD::MemoryAllocationType` ([`rendering_device_driver.h` L157][rdd-memtype]) is `CPU`, `GPU`, and `GPU_MAPPABLE`, the last commented _"Supported on UMA devices or discrete devices with ReBAR."_ `RD` picks `GPU_MAPPABLE` for buffers with initial data when the driver reports `SUPPORTS_GPU_MAPPABLE_BUFFER`, writing in place instead of staging — the [ReBAR/UMA upload path][concept-upload].
- **Persistent dynamic buffers.** `BUFFER_USAGE_DYNAMIC_PERSISTENT_BIT` plus `buffer_persistent_map_advance(buffer, frames_drawn)` give a per-frame ring inside one persistently mapped buffer, with `buffer_get_dynamic_offsets` feeding dynamic uniform/storage offsets — the closest Godot gets to NGA's "write constants into mapped memory".
- **Staging otherwise.** `buffer_update`/`texture_update` copy through `upload_staging_buffers` (a block ring) or, since [PR #90400][pr-90400], through **transfer workers** — per-thread command buffers on a dedicated transfer queue family, synchronized to the main queue with semaphores (`TransferWorker` in [`rendering_device.h` L1705-L1748][rd-transfer]). Loading threads can therefore upload without touching the frame's command stream.
- **The reordering trap.** Because uploads are graph nodes, they are hoisted. The header says so plainly ([`rendering_device.h` L229-L271][rd-buffer-update]): _"Buffer update is queued into the render graph. The render graph will reorder this operation so that it happens together with other buffer_update() in bulk"_ — so two updates of the same buffer around two draws both land before both draws. The public API therefore forbids `buffer_update` inside an open draw or compute list.
- **Device addresses exist but are peripheral.** `BUFFER_CREATION_DEVICE_ADDRESS_BIT` and `buffer_get_device_address` are public ([`rendering_device.h` L275][rd-bda]) and the shader reflection records `has_physical_storage_buffer_addresses`, but the renderers bind through uniform sets; [GPU pointers][concept-bda] are an opt-in for ray tracing and advanced users, not the binding model.
- **Transient attachments.** `TEXTURE_USAGE_TRANSIENT_BIT` requests lazily allocated (memoryless on tilers) attachments, and `get_lazily_memory_used()` reports them. There is no transient-resource aliasing in the graph.

## Binding model

- **Uniform sets = descriptor sets.** `uniform_set_create(uniforms, shader, set_index, linear_pool)` ([`rendering_device.h` L1200][rd-uniform-set]) builds an immutable set validated against the shader's reflected layout for that set index. `UniformType` covers samplers, combined sampler+texture, textures, images, texel buffers, uniform/storage buffers (including `_DYNAMIC` variants), input attachments and acceleration structures.
- **Caching instead of rebuilding.** Sets are hashed into `uniform_set_format_cache`, and the renderer goes through `UniformSetCacheRD::get_cache(shader, set, uniforms…)` ([`uniform_set_cache_rd.h`][uniform-cache]) so a per-frame "create" is usually a lookup. `p_linear_pool = true` allocates from a per-frame linear descriptor pool that is reset wholesale (`linear_uniform_set_pools_reset`) — Vulkan's `linear_descriptor_set_pools` in [`rendering_device_driver_vulkan.h`][vk-h].
- **Push constants** (`*_set_push_constant`) carry per-draw data; since 4.4 they also carry the ubershader's specialization values ([Pipelines](#pipelines-and-shaders)).
- **Set-compatibility rules are abstracted per API.** `API_TRAIT_SHADER_CHANGE_INVALIDATION` ([`rendering_device_driver.h` L908+][rdd-traits]) lets the graph know when a pipeline change invalidates bound sets: _"What Vulkan does"_ (`INCOMPATIBLE_SETS_PLUS_CASCADE`) versus _"What D3D12 does"_ (`ALL_OR_NONE_ACCORDING_TO_LAYOUT_HASH`, keyed by a root-signature layout hash). Metal implements sets with argument buffers (`uses_argument_buffers` in [`metal_objects_shared.h`][mtl-shared]).
- **No bindless.** The Vulkan driver queries neither `descriptorIndexing` nor `runtimeDescriptorArray`; textures for decals, lights and reflections are atlases or fixed-size arrays in sets. This is the classic [slot/descriptor-set binding model][concept-binding], not [bindless][concept-bindless].

## Pipelines and shaders

- **PSO contents.** `render_pipeline_create(shader, framebuffer_format, vertex_format, primitive, rasterization, multisample, depth_stencil, blend, dynamic_state_flags, for_render_pass, specialization_constants)` ([`rendering_device.h` L1284][rd-pipeline]) bakes everything Vulkan 1.0 bakes. [Dynamic state][concept-dynamic] is limited to line width, depth bias, blend constants, depth bounds and the stencil masks/reference (`DYNAMIC_STATE_*` in [`rendering_device_commons.h`][rdc-h]); viewport and scissor are always dynamic.
- **Framebuffer formats, not render passes, at the API.** A pipeline is created against a `FramebufferFormatID` (plus a sub-pass index); the driver creates compatible `VkRenderPass`es itself.
- **Shader path: GLSL → SPIR-V → per-API container.** Godot shaders (its shading language and internal GLSL) compile to SPIR-V (`shader_compile_spirv_from_source`, glslang). A `RenderingShaderContainer` ([`rendering_shader_container.h`][rsc-h], magic `GRSC`, version 2) stores SPIR-V plus reflection (sets, push-constant size, specialization constants, vertex input mask). The D3D12 container converts SPIR-V to DXIL through Mesa's NIR (`godot_nir.h`, `dxil_reassign_driver_locations` in [`rendering_shader_container_d3d12.cpp`][d3d12-container]) — [RandomShaper's write-up][d3d12-shaderland] explains why. The Metal container uses SPIRV-Cross `CompilerMSL` ([`rendering_shader_container_metal.cpp` L324][mtl-container]). See [shader cross-compilation][concept-xc] and [`../shading-languages/spirv-cross.md`][spirv-cross].
- **Shader baking.** Since Godot 4.5, exports can pre-bake the containers (`editor/export/shader_baker/`), skipping SPIR-V → DXIL/MSL at first run ([pipeline compilations doc][pipeline-doc]).
- **Pipeline cache.** `RDD::pipeline_cache_create`/`_serialize` wrap `VkPipelineCache` (and the D3D12/Metal equivalents); `RD` persists it to `user://vulkan/pipelines.<method>.<device>.cache` ([`rendering_device.cpp` L8853][rd-cache-path]) from a worker thread.
- **Ubershaders (4.4).** Godot's materials specialize heavily (cull mode, light counts, features) through specialization constants, so each material × state combination was a new pipeline compiled at draw time — the first-play stutter. [PR #90400][pr-90400] states the problem directly: _"stutters when playing the game for the first time … this is pretty much the entire root of the problem"_. The fix keeps one extra shader variant whose "specialization constants are pulled from push constants instead". At draw time the renderer asks a `PipelineHashMapRD` for the specialized pipeline; on a miss it starts a background compile and draws with the ubershader pipeline this frame ([`render_forward_clustered.cpp` L505-L543][fc-ubershader]):

  ```cpp
  // servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp (abridged)
  while (pipeline_key.ubershader < ubershader_iterations) {     // 0 = specialized, 1 = ubershader
      if (pipeline_key.ubershader) {
          pipeline_key.shader_specialization = {};
          pipeline_key.cull_mode = RD::POLYGON_CULL_DISABLED;  // cull mode moves to push constants
      } else {
          pipeline_key.shader_specialization = pipeline_specialization;
          pipeline_key.cull_mode = cull_mode;
      }
      RSE::PipelineSource pipeline_source = pipeline_key.ubershader ? RSE::PIPELINE_SOURCE_DRAW
                                                                    : RSE::PIPELINE_SOURCE_SPECIALIZATION;
      pipeline_rd = shader->pipeline_hash_map.get_pipeline(pipeline_key, pipeline_hash,
                                                           pipeline_key.ubershader, pipeline_source);
      if (pipeline_rd.is_valid()) { break; } else { pipeline_key.ubershader++; }
  }
  ```

  Ubershader pipelines themselves are precompiled at load time — when an `ArrayMesh` loads (possibly on a background thread) and when the renderer builds its surface cache — so the draw-time fallback is itself never compiled at draw time. `PipelineSource` (`CANVAS`, `MESH`, `SURFACE`, `DRAW`, `SPECIALIZATION` in `rendering_server_enums.h`) feeds the debugger's per-source compilation monitors. The documented limits: _"The engine does not currently feature precompilation for 2D elements"_, and the scheme needs _"functionality only available in modern low-level graphics APIs"_ ([pipeline compilations doc][pipeline-doc]). The PR lists the costs: one more shader variant, longer loads, more pipelines in memory.

## Synchronization

- **Fully automatic, graph-based.** The renderer never sees a barrier. Each `RD` call that touches a resource records a `ResourceUsage` (`RESOURCE_USAGE_TEXTURE_SAMPLE`, `…_STORAGE_IMAGE_READ_WRITE`, `…_ATTACHMENT_COLOR_READ_WRITE`, … — [`rendering_device_graph.h` L155-L181][graph-usage]) against a per-resource `ResourceTracker`. `_add_command_to_graph` ([`rendering_device_graph.cpp` L386][graph-add]) turns read-after-write, write-after-read and usage changes into adjacency edges. Texture usage changes always count as writes, because a layout transition is a write.
- **One node per list, not per draw.** A whole draw list or compute list is one node whose resource set is the union of its uniform sets, vertex/index buffers and attachments. The [announcement][acyclic-article] reports a benchmark that "would have reached hundreds of thousands of nodes" falling to "about 300 nodes per frame".
- **Topological sort + levels + grouped barriers.** `RenderingDeviceGraph::end` ([`rendering_device_graph.cpp` L2634][graph-end]) runs Kahn's algorithm, assigns each command a level (longest path from a root), and sorts within a level by a `PriorityTable` that batches copies (1), texture operations (2), draw lists (3), compute (4) and ray tracing (7). `_group_barriers_for_render_commands` ([L1397][graph-group]) then emits **one** merged `command_pipeline_barrier` per level: OR-ed stage masks, one global memory barrier, plus the image layout transitions. This is a [render graph][concept-rendergraph] in the "frame-wide command reordering" sense, with no pass declarations and no transient aliasing.
- **Buffer barriers are kept only as a driver workaround.** The header is blunt ([`rendering_device_graph.h` L41-L47][graph-buffer-barriers]):

  > _"Buffer barriers have not shown any significant improvement or shown to be even detrimental to performance. However, there are currently some known cases where using them can solve problems that using singular memory barriers does not, probably due to driver issues"_

  Memory barriers are pushed regardless (`// Memory barriers are pushed regardless of buffer barriers being used or not.`, [L613-L618][graph-memory-barrier]). This is production evidence for the [global-barrier][concept-barriers] position.

- **[Image layouts][concept-layouts] remain.** `_usage_to_image_layout` maps each usage to a `TextureLayout` (Vulkan's set), and the D3D12 enhanced-barrier path maps those to `D3D12_BARRIER_LAYOUT`s. Layout tracking is the main reason textures need per-resource trackers at all.
- **Per-API honesty about barriers.** `API_TRAIT_HONORS_PIPELINE_BARRIERS` ([`rendering_device_driver.cpp` L40][rdd-cpp]) is `1` on Vulkan. D3D12 returns `enhanced_barriers_supported` ([`rendering_device_driver_d3d12.cpp` L6095][d3d12-trait]); without enhanced barriers the D3D12 driver tracks legacy `D3D12_RESOURCE_STATES` itself (`_resource_transition_batch`). Metal defaults to `Barriers` mode with untracked resources and fences, but `GODOT_MTL_SYNC_MODE=none` and virtualized GPUs fall back to Metal's own hazard tracking ([`rendering_device_driver_metal.cpp` L2871-L2878][mtl-sync]).
- **Queues and CPU sync.** Binary semaphores and fences only (`fence_create`, `semaphore_create` in `RDD`); no [timeline semaphores][concept-timeline] in the interface. The main queue does graphics and compute; transfer workers use a transfer-capable family; a separate present queue is used when needed. There is no async compute: the announcement lists dedicated compute queues as future work.
- **Cost.** Graph construction and sorting were measured at under 1% of frame CPU time, against nearly 30% for Vulkan calls and draw-list serialization ([announcement][acyclic-article]).

## Commands and submission

- **Lists, not command buffers.** Users open `draw_list_begin(framebuffer, draw_flags, clear_colors, …)` ([`rendering_device.h` L1559][rd-draw-list]) or `compute_list_begin()` ([L1689][rd-compute-list]), and record binds, push constants, draws and dispatches. These are serialized into compact instruction streams inside graph nodes (`DrawListBindPipelineInstruction`, `DrawListDrawIndexedInstruction`, …) and replayed into driver command buffers in `_run_draw_list_command`. Command buffers, pools and per-frame recycling are internal (`Frame` in `rendering_device.h` L1802).
- **[Render passes][concept-tbdr] come from the graph.** `draw_list_begin` takes `DrawFlags` (clear/ignore per attachment) instead of load/store ops; the graph decides the final `AttachmentLoadOp`/`StoreOp` (including discarding attachments nobody reads later, `_check_discardable_attachment_dependency`) and calls `_render_pass_create_from_graph` with them.
- **Multithreaded recording is limited.** `RD` is driven from the render thread. Split draw lists (`draw_list_begin_split`) and secondary command buffers exist in the graph, but `SECONDARY_COMMAND_BUFFERS_PER_FRAME` is `0` ([`rendering_device.cpp` L155][rd-secondary]). The 4.3 announcement says they were disabled after an NVIDIA issue blanked the editor. Real parallelism is in transfer workers and background pipeline compilation, plus **local devices**: `create_local_device()` ([L1959][rd-local]) gives an independent `RenderingDevice` with its own `submit()`/`sync()` for GPU work off the main frame (lightmapping, compute tools).
- **Indirect.** `draw_list_draw_indirect` (with count buffers in `RDD`) and `compute_list_dispatch_indirect`. No multi-draw with per-draw root data and no mesh shaders in `RDD`; Godot's renderers are CPU-driven. Ray tracing (BLAS/TLAS builds, ray-tracing pipelines, SBTs) is in the driver interface at this revision.

## Presentation and device lifecycle

- **WSI.** `RenderingContextDriver` ([`rendering_context_driver.h`][rcd-h]) owns instance, adapters and per-window surfaces. `RDD` owns swapchains (`swap_chain_create`, `swap_chain_acquire_framebuffer`, `swap_chain_resize`, pre-rotation degrees for Android, HDR and colour-space queries). `command_queue_execute_and_present` folds submit and present into one driver call.
- **Frame pacing.** `rendering/rendering_device/vsync/frame_queue_size` (frames in flight, at least 2) and `swapchain_image_count` are project settings ([`rendering_device.cpp` L8633][rd-frames]). `swap_chain_set_max_fps` is an optional driver hook.
- **[Device loss][concept-device-loss] is fatal.** On `VK_ERROR_DEVICE_LOST` the Vulkan driver prints GPU breadcrumbs and a `VK_EXT_device_fault` report, then calls `CRASH_NOW_MSG("Vulkan device was lost…")` ([`rendering_device_driver_vulkan.cpp` L3339-L3342][vk-lost]). There is no recreate-and-reupload path. The investment goes into diagnosis: breadcrumbs (`command_insert_breadcrumb`, `--accurate-breadcrumbs`), fault reports and memory reports.
- **Headless.** The class reference says _"RenderingDevice is not available when running in headless mode or when using the Compatibility rendering method"_ ([class reference][class-rd]). A local device can still be created in a windowed Compatibility project ([PR #83452][pr-83452]); whether a windowless process can drive a device on a software adapter (lavapipe, WARP) was not verified.

## Portability and hardware floor

- **Backends at this revision:** Vulkan (Windows, Linux, Android, and macOS/iOS through MoltenVK), Direct3D 12 (Windows), Metal (Apple Silicon macOS, iOS, visionOS). OpenGL ES 3 / WebGL 2 is a separate renderer and a separate code base. There is no WebGPU driver, although the 4.8 class reference names WebGPU among the APIs `RD` "assumes knowledge of".
- **Floors:** the Vulkan context accepts `VK_API_VERSION_1_0` instances ([`rendering_context_driver_vulkan.cpp` L416][vkctx-version]), uses `VkRenderPass` (`vkCreateRenderPass2KHR` when present) and classic `vkCmdPipelineBarrier`; D3D12 starts at `D3D_FEATURE_LEVEL_11_0` and probes shader models up to 6.6; Metal enumerates `GPUFamilyApple1`–`Apple9` and crashes on anything else. Intel Macs use MoltenVK.
- **Capability querying.** `limit_get(Limit)`, `has_feature(Features)`, `api_trait_get(ApiTrait)` (the traits encode API differences the graph must respect: texture transfer alignment, whether buffers or textures need transitions, whether clears use the copy engine), plus multiview, VRS and fragment-density-map capability structs.
- **Tile-based GPUs are first-class.** The **Mobile** renderer targets TBDR GPUs. It uses multi-pass framebuffers (`FramebufferPass`, `draw_list_switch_to_next_pass`) that map to Vulkan subpasses and input attachments, transient attachments, and graph-chosen load/store ops. This is the reverse of NGA's position that subpasses were a misstep; see [render passes and tile-based GPUs][concept-tbdr].

## Tooling and validation

- `RD` validates aggressively in debug builds (`ERR_FAIL_*` on every call). `RDD` deliberately does not.
- `--gpu-validation` enables the API validation layers; `--gpu-abort` aborts on validation errors; `--generate-spirv-debug-info` makes shaders source-debuggable in RenderDoc; `--accurate-breadcrumbs` forces barriers between breadcrumbs to localize GPU resets ([`main/main.cpp` L606-L614][main-cpp]).
- Debug labels (`command_begin_label`, surfaced as `draw_command_begin_label`), object names (`set_object_name`), timestamp queries, and the 4.3 graph's `PRINT_COMMAND_RECORDING` dumps. The graph's reordering makes captures differ from recording order; the announcement calls debugging _"the weak point of this approach"_.

## Overhead

- **Measured by the project:** 5–15% lower frame time on standard post-processing scenes after the graph, more on particle-heavy scenes; "~2,500 lines of code were removed" from `RD` and the two renderers; graph build and sort under 1% of frame CPU ([announcement][acyclic-article], 2024-02). Tracked resources in a W4 Games scene fell "from over 20 thousand to less than a thousand" by not tracking static resources. Static resources pay instead with a full synchronization the first time a tracked one is modified.
- **Per-call costs:** `RID` lookup plus validation in `RD`, an instruction appended to a graph node, then replay into the driver. Uniform-set caching hashes uniform arrays. The pipeline hash map hashes a `PipelineKey` per draw-state change. Before 4.4 the per-material pipeline cache structure held "160 KB in just pointers in Forward+ for any single material" ([PR #90400][pr-90400]).
- A Vulkanised 2024 talk by the rendering team is reported to show about 10% frame-time reduction and far fewer barriers ([slides][vulkanised-2024]); not independently checked here.

## API surface and ergonomics

- **Size:** `rendering_device_driver.h` is 973 lines with 153 `virtual` declarations; `rendering_device.h` is 2,091 and `rendering_device_commons.h` 1,179 (counts by `git show <sha>:<path> | wc -l`). For comparison the NGA prototype header is claimed at ~150 lines ([NGA][nga]).
- **Handles:** `RD` returns `RID`s (64-bit ids into typed `RID_Owner` pools, freed with `free_rid`). `RDD` uses typed 64-bit `…ID` structs (`DEFINE_ID(Buffer)`, …) that hold native handles or pointers to `PagedAllocator`-backed bookkeeping.
- **Language binding:** C++ classes with virtual dispatch and Godot containers (`Vector`, `VectorView`, `BitField`, `RID`), not a C ABI. `RD` is exposed to scripts and GDExtension through `ClassDB` (`rendering_device_binds.cpp`), so a D program could reach it only as a Godot extension. The `RD`/`RDD` split is the reusable idea, not the code.

---

## Strengths

- **The `RD`/`RDD` split is the right seam.** Validation, tracking and policy in one place; drivers stay thin. Metal and D3D12 were added without touching the renderers.
- **Automatic barriers at near-zero CPU cost**, by tracking per list rather than per draw and emitting one grouped barrier per dependency level.
- **Honest measurement of barrier granularity:** buffer barriers kept only as a driver workaround, global memory barriers by default.
- **A shipped, documented answer to pipeline stutter** that needs neither `VK_EXT_graphics_pipeline_library` nor user-provided PSO lists: ubershaders with push-constant specialization, background compilation, load-time precompilation, per-source monitors.
- **Real mobile/TBDR support:** subpasses, transient attachments, graph-chosen load/store ops.
- **Broad, old hardware floor** (Vulkan 1.0 class, D3D12 FL 11_0), because nothing requires bindless, BDA or dynamic rendering.
- **Good GPU-crash diagnostics:** breadcrumbs, `VK_EXT_device_fault`, memory reports.

## Weaknesses

- **Vulkan 1.0's object model is baked into the interface:** render passes, framebuffers, descriptor sets, image layouts, binary semaphores. D3D12 and Metal translate it, and the design cannot follow GPU-pointer or descriptor-heap designs without an interface change.
- **No bindless, no GPU-driven rendering, no async compute, no timeline semaphores** at this revision.
- **Reordering surprises:** `buffer_update` hoisting is a documented trap that the public API has to guard against, and captures do not match recording order.
- **Single-threaded command recording** in practice: secondary command buffers are compiled out.
- **Device loss crashes the process.**
- **Ubershaders cost** an extra shader variant, longer loads and more resident pipelines, and 2D is not precompiled.
- Not reusable outside Godot: C++ with engine containers, no C ABI.

## Key design decisions and trade-offs

| Decision                                                                    | Rationale                                                                            | Trade-off                                                                                               |
| --------------------------------------------------------------------------- | ------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------- |
| Split `RD` (tracked, validated) from `RDD` (thin, unvalidated) — PR #83452  | Remove duplicated bookkeeping; make new backends cheap                               | `RDD` mirrors Vulkan; other APIs carry translation layers (D3D12 legacy states, Metal argument buffers) |
| Enums and structs follow Vulkan values and layout                           | Vulkan driver can pass arrays through (`ARRAYS_COMPATIBLE`)                          | The abstraction's vocabulary is Vulkan 1.0's, layouts and render passes included                        |
| Automatic acyclic command graph, one node per list — PR #84976              | Renderers never write barriers; reordering exposes parallelism; fixed many sync bugs | Hoisted uploads surprise users; harder debugging; no pass-level aliasing                                |
| One merged barrier per dependency level; buffer barriers only as workaround | Measured: per-buffer barriers did not help or hurt                                   | Coarser sync on hardware that could exploit per-resource barriers                                       |
| Ubershaders with push-constant specialization — PR #90400                   | Never compile at draw time; draw immediately, specialize in background               | Extra variant, slower ubershader frames until specialization lands, more memory                         |
| Uniform sets with caching and linear per-frame pools                        | Works on every Vulkan 1.0 / FL 11_0 device                                           | Descriptor churn and hashing versus a bindless heap; caps on textures per draw                          |
| `GPU_MAPPABLE` memory when ReBAR/UMA exists                                 | Skip staging for initial data and dynamic buffers                                    | Falls back to staging and transfer workers elsewhere; two code paths                                    |
| Crash on device loss, invest in breadcrumbs                                 | Recovery across all engine state is very costly; diagnosis matters more to users     | No resilience to TDRs or driver resets                                                                  |

## Relevance to sparkles

- **Borrow the seam.** A D RHI for `sparkles:ui-vulkan` and successors benefits from the same split: a thin, unvalidated per-API driver layer, and above it one validating, tracking layer. In D the driver layer can be a compile-time policy (design by introspection) instead of a vtable.
- **Borrow per-list tracking and grouped global barriers** if sparkles keeps automatic sync. Godot's measurement that buffer barriers did not pay off matches NGA's argument and makes a "stage masks + memory barrier + image layouts only" design defensible even on a Vulkan 1.x floor.
- **Avoid hoisting user-visible uploads.** If sparkles reorders, uploads should be explicit graph inputs or done through mapped memory (`GPU_MAPPABLE`-style), so recording order means what it says.
- **Pipeline strategy:** a 2D canvas renderer has few PSOs, but the ubershader-plus-background-specialization pattern is a cheap insurance policy if material variety grows. It is also the alternative to NGA's "shrink the PSO" approach on hardware without graphics pipeline libraries.
- **Keep TBDR in view.** sparkles targets Android; Godot's Mobile renderer shows that load/store ops and transient attachments chosen by the graph (not the user) work well on tilers.
- **Headless CI:** Godot does not support headless `RD`. sparkles' lavapipe CI requirement is stricter than Godot's, so device creation must not assume a surface.

---

## Sources

- [godotengine/godot at `8f2e46bc`][repo-sha] — source tree surveyed (`4.8-beta`, 2026-11-25)
- [`servers/rendering/rendering_device_driver.h`][rdd-h] — driver interface and its design principles
- [`servers/rendering/rendering_device.h`][rd-h] — public device; `buffer_update` reordering remark; transfer workers
- [`servers/rendering/rendering_device_graph.h`][graph-h] / [`rendering_device_graph.cpp`][graph-cpp] — the acyclic command graph
- [`drivers/vulkan/rendering_device_driver_vulkan.cpp`][vk-cpp] · [`drivers/d3d12/rendering_device_driver_d3d12.cpp`][d3d12-cpp] · [`drivers/metal/rendering_device_driver_metal.cpp`][mtl-cpp]
- [`servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp`][fc-ubershader] — ubershader fallback at draw time
- [PR #83452 — Split `RenderingDevice` into API-agnostic and `RenderingDeviceDriver` parts][pr-83452] (`RandomShaper`, merged 2023-12-20)
- [PR #87340 — Finish splitting functionality into `RenderingDeviceDriver`][pr-87340] (`DarioSamo`, merged 2024-02-12)
- [PR #70315 — Direct3D 12 rendering driver (Mesa NIR approach)][pr-70315] (`RandomShaper`, merged 2023-12-12)
- [PR #84976 — Acyclic Command Graph for Rendering Device][pr-84976] (`DarioSamo`, merged 2024-01-09)
- [PR #88199 — Metal support for macOS (arm64) and iOS][pr-88199] (`stuartcarnie`, merged 2024-08-21)
- [PR #90400 — Ubershaders and pipeline pre-compilation (and dedicated transfer queues)][pr-90400] (`DarioSamo`, merged 2024-10-03)
- [GPU synchronization in Godot 4.3 is getting a major upgrade][acyclic-article] (godotengine.org, 2024-02-16)
- [Godot rendering priorities: January 2024][priorities-2024-01] (Clay John, 2024-01-16)
- [D3D12 adventures in shaderland][d3d12-shaderland] (godotengine.org, `RandomShaper`)
- [`RenderingDevice` class reference][class-rd] · [Internal rendering architecture][arch-doc] · [Reducing stutter from shader (pipeline) compilations][pipeline-doc]
- [Vulkanised 2024 — Godot talk slides (Clay John)][vulkanised-2024]
- Related in this tree: [concepts][concepts] · [index][index] · [comparison][comparison] · [No Graphics API][nga] · [Unreal RHI][unreal] · [Filament backend][filament] · [Wicked Engine][wicked] · [`../vulkan/` (Vulkan wrappers)][vulkan-tree]

<!-- References -->

[repo]: https://github.com/godotengine/godot
[repo-sha]: https://github.com/godotengine/godot/tree/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4
[rdd-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_driver.h
[rdd-principles]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_driver.h#L32-L46
[rdd-memtype]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_driver.h#L157-L161
[rdd-traits]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_driver.h#L908-L934
[rdd-cpp]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_driver.cpp#L38-L44
[rd-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h
[rd-buffer-update]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L229-L271
[rd-bda]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L275
[rd-uniform-set]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L1200
[rd-pipeline]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L1284
[rd-draw-list]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L1559
[rd-compute-list]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L1689
[rd-transfer]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L1705-L1748
[rd-local]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.h#L1959
[rd-secondary]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.cpp#L155
[rd-frames]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.cpp#L8633
[rd-cache-path]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device.cpp#L8853-L8855
[rdc-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_commons.h
[graph-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.h
[graph-buffer-barriers]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.h#L41-L47
[graph-usage]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.h#L155-L181
[graph-cpp]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.cpp
[graph-add]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.cpp#L386
[graph-memory-barrier]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.cpp#L613-L618
[graph-group]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.cpp#L1397
[graph-end]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_device_graph.cpp#L2634
[rcd-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_context_driver.h
[rsc-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/rendering_shader_container.h
[uniform-cache]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/renderer_rd/uniform_set_cache_rd.h
[copy-effects]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/renderer_rd/effects/copy_effects.cpp#L400-L450
[fc-ubershader]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/servers/rendering/renderer_rd/forward_clustered/render_forward_clustered.cpp#L505-L543
[vk-cpp]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/vulkan/rendering_device_driver_vulkan.cpp
[vk-h]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/vulkan/rendering_device_driver_vulkan.h
[vk-lost]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/vulkan/rendering_device_driver_vulkan.cpp#L3339-L3342
[vkctx-version]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/vulkan/rendering_context_driver_vulkan.cpp#L416
[d3d12-cpp]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/d3d12/rendering_device_driver_d3d12.cpp
[d3d12-trait]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/d3d12/rendering_device_driver_d3d12.cpp#L6095-L6098
[d3d12-container]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/d3d12/rendering_shader_container_d3d12.cpp
[mtl-cpp]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/metal/rendering_device_driver_metal.cpp
[mtl-sync]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/metal/rendering_device_driver_metal.cpp#L2871-L2878
[mtl-shared]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/metal/metal_objects_shared.h
[mtl-container]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/drivers/metal/rendering_shader_container_metal.cpp#L324
[main-cpp]: https://github.com/godotengine/godot/blob/8f2e46bca3c1cca8f3b759a0eaf67e44082b81a4/main/main.cpp#L606-L614
[pr-83452]: https://github.com/godotengine/godot/pull/83452
[pr-87340]: https://github.com/godotengine/godot/pull/87340
[pr-70315]: https://github.com/godotengine/godot/pull/70315
[pr-84976]: https://github.com/godotengine/godot/pull/84976
[pr-88199]: https://github.com/godotengine/godot/pull/88199
[pr-90400]: https://github.com/godotengine/godot/pull/90400
[acyclic-article]: https://godotengine.org/article/rendering-acyclic-graph/
[priorities-2024-01]: https://godotengine.org/article/rendering-priorities-january-2024/
[d3d12-shaderland]: https://godotengine.org/article/d3d12-adventures-in-shaderland/
[class-rd]: https://docs.godotengine.org/en/stable/classes/class_renderingdevice.html
[arch-doc]: https://docs.godotengine.org/en/stable/engine_details/architecture/internal_rendering_architecture.html
[pipeline-doc]: https://docs.godotengine.org/en/stable/tutorials/performance/pipeline_compilations.html
[vulkanised-2024]: https://dev.vulkan.org/user/pages/09.events/vulkanised-2024/vulkanised-2024-clay-john-godot.pdf
[vma]: https://gpuopen.com/vulkan-memory-allocator/
[spirv-cross]: ../shading-languages/spirv-cross.md
[vulkan-tree]: ../vulkan/index.md
[concepts]: ./concepts.md
[index]: ./index.md
[comparison]: ./comparison.md
[nga]: ./no-graphics-api/index.md
[unreal]: ./unreal-rhi.md
[filament]: ./filament-backend.md
[wicked]: ./wicked-engine.md
[concept-rhi]: ./concepts.md#render-hardware-interface-rhi
[concept-tiers]: ./concepts.md#abstraction-tiers
[concept-bda]: ./concepts.md#gpu-pointers-buffer-device-address
[concept-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[concept-binding]: ./concepts.md#binding-models
[concept-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[concept-dynamic]: ./concepts.md#dynamic-state
[concept-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[concept-layouts]: ./concepts.md#image-layouts
[concept-rendergraph]: ./concepts.md#render-graphs
[concept-timeline]: ./concepts.md#timeline-semaphores
[concept-tbdr]: ./concepts.md#render-passes-and-tile-based-gpus
[concept-xc]: ./concepts.md#shader-cross-compilation
[concept-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[concept-device-loss]: ./concepts.md#device-loss
