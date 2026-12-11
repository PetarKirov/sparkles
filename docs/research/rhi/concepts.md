# Shared Concepts: Render Hardware Interface Vocabulary

The shared vocabulary of this survey. Each term is defined once and grounded in the
native APIs and the surveyed systems. Every term carries the question the whole tree
asks of it: **which retained object or bookkeeping does it need, and does modern
hardware still need it?** That question is the thesis of
[No Graphics API][nga], and every term is asked it on equal terms, without assuming
the answer.

> **Scope.** This is a _reference_ document, not a deep-dive. Vulkan synchronization
> primitives (pipeline barriers, events, fences, binary semaphores, queue-family
> ownership transfer, `externsync`) are defined in the sibling
> [Vulkan bindings tree's concepts][vk-concepts] and only summarized here. Shader
> languages and translators (Slang, naga, SPIRV-Cross, DXC, D→SPIR-V) live in the
> [shading-languages tree][sl-concepts]. The window-system side (swapchains, present
> modes, pacing) lives in the [window-system-integration tree][wsi].

**Last reviewed:** December 11, 2026

---

## Render Hardware Interface (RHI)

A **Render Hardware Interface** is the layer a renderer is written against instead of a
native graphics API (Vulkan, Direct3D 12, Metal, OpenGL, WebGPU). The term comes from
Unreal Engine (`FRHICommandList`, `RHICreateTexture`, …; see [unreal-rhi][unreal]). The
library world calls the same layer a "graphics abstraction" (bgfx, sokol_gfx, LLGL), a
"rendering interface" (NRI, NVRHI) or a "GPU API" (SDL_GPU). An RHI does two jobs, and
the systems in this survey weigh them differently:

1. **Portability.** One API over several native backends, with capability queries for
   what differs.
2. **Simplification.** Hiding what the native API forces on the application:
   allocation, descriptor management, barriers, pipeline permutations.

The native APIs themselves are moving toward the simplifications RHIs used to supply
([native-apis][native]). That shrinks the second job and makes a _thin_ RHI viable.

## Abstraction tiers

The [Master Catalog][catalog] places every subject on one of these rungs. They are
ordered by how much state the layer keeps on the application's behalf.

| Tier                             | Keeps on the application's behalf                        | Barriers                            | Examples                                                                                             |
| -------------------------------- | -------------------------------------------------------- | ----------------------------------- | ---------------------------------------------------------------------------------------------------- |
| **Native-API proposal / native** | Nothing; it is the API                                   | Explicit                            | [No Graphics API][nga], Vulkan, D3D12, Metal 4, [WebGPU][webgpu]                                     |
| **Thin cross-API layer**         | Little: handle translation, small caches                 | Explicit (resource lists or global) | [NRI][nri], [The Forge][forge], `wgpu-hal` ([wgpu][wgpu]), [NoGraphicsAPI][nga-impl], [blade][blade] |
| **Bindless-first Vulkan layer**  | One global descriptor heap; a task graph above it        | Graph-derived, or explicit          | [Daxa][daxa]                                                                                         |
| **Tracked cross-API RHI**        | Per-resource state; barriers derived at record or submit | Automatic, with opt-outs            | [NVRHI][nvrhi], `wgpu` ([wgpu][wgpu]), [Diligent][diligent], [SDL_GPU][sdl], [LLGL][llgl]            |
| **Immediate / legacy-style**     | Everything: GL-era slots; the backend owns all sync      | Not exposed                         | [sokol_gfx][sokol], [bgfx][bgfx]                                                                     |
| **Engine RHI**                   | Whatever the engine needs; usually a render graph above  | Render graph or tracked             | [Unreal RHI][unreal], [Godot RenderingDevice][godot], [Filament][filament], [Wicked Engine][wicked]  |

A higher rung is not "worse". Tracking buys safety and a smaller API, and pays for it in
CPU time per command and in opacity (see [comparison § overhead][cmp-overhead]).

## Retained objects vs. immediate data

A **retained object** is an API object the driver creates ahead of time and the
application refers to by handle: `VkBuffer`, `VkDescriptorSetLayout`,
`VkPipelineLayout`, `ID3D12RootSignature`, `WGPUBindGroup`. **Immediate data** is plain
memory the application writes and the GPU reads: a struct in a mapped heap, an index in a
descriptor heap, a 64-bit address. No Graphics API's central claim is that most retained
objects in today's APIs exist to describe hardware that is gone:

> "If we were to design an API tailored for modern GPUs today, it wouldn’t need most of
> these persistent “retained mode” objects." — Aaltonen, [No Graphics API][nga-blog],
> § _Modern APIs?_

The retained objects no design can drop are the ones fixed-function hardware consumes.
Render targets and depth buffers are read by a rasterizer that is not bindless. Pipeline
state is compiled into shader microcode. Textures have opaque, swizzled, compressed
layouts ([§ Hardware baseline](#hardware-baseline)).

## GPU pointers (buffer device address)

A **GPU pointer** is a 64-bit virtual address that a shader can dereference. Vulkan
exposes it as **buffer device address** (BDA: `VK_KHR_buffer_device_address`, core since
Vulkan 1.2, `vkGetBufferDeviceAddress`; see the [Vulkan spec appendix][vk-bda]). D3D12
exposes it as `GetGPUVirtualAddress` for root descriptors, but HLSL has no pointer type.
Metal exposes `MTLBuffer.gpuAddress`, and MSL pointers have been in the language since
Metal 1. CUDA is built on GPU pointers.

A pointer-based API removes buffer _descriptors_: a struct can hold pointers to other
structs, and vertex data is fetched by index from a pointer instead of through a
vertex-input layout. The cost moves to the shading language, which must express pointers
with alignment and aliasing rules. [Slang][sl-slang], MSL and CUDA can. GLSL
(`GL_EXT_buffer_reference`) can, awkwardly. HLSL cannot (see
[shading-languages][sl-concepts]). Vulkan's 2026 additions go one step further.
`VK_KHR_device_address_commands` lets commands take addresses instead of buffer objects:

> "This extension enables applications to use device addresses in place of buffer objects
> for most functionality." — [`VK_KHR_device_address_commands` appendix][vk-dac]

## Bindless and descriptor heaps

A **descriptor** is the hardware record a shader needs to sample a texture or address a
typed resource: format, dimensions, swizzle, compression metadata. Its size is 32–64 bytes
on current GPUs (see [no-graphics-api § texture bindings][nga-tex]). **Bindless** means a
shader selects descriptors by a runtime index into one large table, instead of the CPU
binding each descriptor to a slot before every draw. A **descriptor heap** is that table,
held in memory the application manages:

| API     | Mechanism                                                                                                | Who writes descriptors                                |
| ------- | -------------------------------------------------------------------------------------------------------- | ----------------------------------------------------- |
| D3D12   | Shader Model 6.6 `ResourceDescriptorHeap[i]` / `SamplerDescriptorHeap[i]`                                | CPU through `CreateShaderResourceView`, not raw bytes |
| Vulkan  | `VK_EXT_descriptor_indexing` (1.2) → `VK_EXT_descriptor_buffer` (2022) → `VK_EXT_descriptor_heap` (2026) | CPU or GPU, raw bytes (buffer/heap)                   |
| Metal 4 | Argument buffers holding 64-bit `MTLResourceID`s; texture view pools                                     | CPU writes handles                                    |
| WebGPU  | None in the 2026 core: bind groups only; bindless is a proposal                                          | n/a                                                   |

The Vulkan heap extension states its intent directly:

> "This extension also eliminates descriptor sets and pipeline layouts completely;
> instead applications can look descriptors up solely by their offset into a heap." —
> [`VK_EXT_descriptor_heap` appendix][vk-heap]

The hardware caveat is **non-uniform indexing**. When lanes of one SIMD wave index
different descriptors, some GPUs (AMD, per the blog) run a scalarization loop. Shaders
must still mark such indices (`NonUniformResourceIndex`, `nonuniformEXT`). For the Vulkan
side of bindless, see the [Vulkan tree's bindless concept][vk-bindless].

## Binding models

A **binding model** is how a draw or dispatch receives its resources. The surveyed
systems use five, from most retained to least:

1. **Slots.** Numbered binding points per stage and resource type, as in GL and D3D11.
   [sokol_gfx][sokol], [bgfx][bgfx] and [SDL_GPU][sdl] (slots by stage, type and index)
   use them.
2. **Descriptor sets / bind groups.** Retained groups of descriptors matched to a
   pipeline layout: Vulkan `VkDescriptorSet` + `VkPipelineLayout`, WebGPU `GPUBindGroup`
   - `GPUBindGroupLayout`. [NVRHI][nvrhi] (binding sets) and [NRI][nri] (descriptor
     sets) use them.
3. **Root signatures / resource signatures.** D3D12's root signature generalizes sets
   into a per-pipeline table of root constants, root descriptors and descriptor tables.
   [Diligent][diligent] (`IPipelineResourceSignature`) and [The Forge][forge] model it.
4. **Bindless heap + push constants.** One global heap; each draw pushes indices or
   pointers as constants. [Daxa][daxa] and [Wicked Engine][wicked] use it, and so do
   Unreal and Godot as an opt-in path.
5. **Root arguments.** See [below](#root-arguments).

## Root arguments

**Root arguments** are No Graphics API's binding model: each draw or dispatch receives one
64-bit GPU pointer to an application-written struct. The struct holds every pointer,
texture index and constant the shader needs, and the CPU and the shader share its
declaration:

> "The shader kernel receives a single 64-bit pointer, which we cast to our desired
> struct" — [No Graphics API][nga-blog], § _Root arguments_

The implementation passes the root address through Vulkan push constants, or through a
Metal 4 argument table ([nga-impl][nga-impl]). Its consequences: the application owns the
root's memory and lifetime, typically in a per-frame bump allocator. GPU work can write
roots for later draws. There is no pipeline layout to keep in agreement with the shader.

## Pipeline state objects and the PSO explosion

A **pipeline state object** (PSO) bakes shaders together with the fixed-function state
the driver must compile into them: vertex input, blend, rasterizer, depth/stencil,
attachment formats, and in Vulkan 1.0 the render pass and pipeline layout. Every
combination an engine renders needs its own PSO. Because creation means a shader compile,
it is slow, which causes hitches on first use and multi-gigabyte shader caches. Engines
answer with precaching ([Unreal][unreal]), ubershaders plus background specialization
([Godot][godot]) and graphics pipeline libraries. The blog names the problem directly:

> "The PSO permutation explosion is the biggest problem we need to solve." —
> [No Graphics API][nga-blog], § _Modern APIs?_

Every design shrinks the PSO the same way: it moves state out into
[dynamic state](#dynamic-state) and binding layout out into
[bindless](#bindless-and-descriptor-heaps). What stays is what the hardware really
compiles in: shaders, attachment formats, blend on some GPUs, and topology class.

## Dynamic state

**Dynamic state** is pipeline state that is set on the command buffer instead of baked
into the PSO. Vulkan has grown it steadily: core 1.3 (`VK_EXT_extended_dynamic_state{,2}`),
`VK_EXT_extended_dynamic_state3`, and the PSO-free `VK_EXT_shader_object`. D3D12 still
bakes depth/stencil into the PSO, except stencil reference and depth bias. Metal has
always kept depth/stencil as a separate `MTLDepthStencilState`. No Graphics API proposes
separate depth/stencil and blend objects. NoGraphicsAPI keeps blend in the PSO and makes
viewport, scissor and depth/stencil command state ([nga-impl][nga-impl]).

## Barriers: resource lists vs. global

A **barrier** orders a producer's writes before a consumer's reads, and makes the written
data visible through the right caches. APIs differ in what a barrier names:

- **Resource-list barriers** name each buffer or image, with its old and new state or
  layout. Examples: `VkBufferMemoryBarrier2`/`VkImageMemoryBarrier2`, D3D12
  `ResourceBarrier` and Enhanced Barriers, [NRI][nri], [The Forge][forge],
  [Wicked Engine][wicked].
- **Global barriers** name only producer and consumer stages and access types:
  `VkMemoryBarrier2`, Metal 4 stage barriers, No Graphics API's
  `gpuBarrier(cb, STAGE before, STAGE after, HAZARD_FLAGS)`, and [blade][blade]'s
  catch-all barrier between passes.

The blog's case for global barriers is architectural. It argues that coherent last-level
caches (AMD RDNA onward) leave only stage ordering and a few special hazards (indirect
arguments, descriptors, depth/stencil) to express. In its words: "modern GPU hardware
doesn’t really care about individual resources." The counter-case is that per-resource
transitions still drive compression and decompression on some hardware, and that the blog
concedes exceptions ("Some GPUs still need to decompress data in special cases"). The
[comparison][cmp-sync] weighs the evidence. For the Vulkan primitives themselves, see the
[Vulkan tree's concepts § pipeline barriers][vk-barriers].

## Image layouts

An **image layout** (Vulkan `VkImageLayout`, D3D12 resource states and Enhanced Barriers
layouts) declares how an image's memory is arranged for its next use. On older hardware a
layout change could decompress or resolve compression metadata. Since 2025,
`VK_KHR_unified_image_layouts` lets an application keep almost every image in `GENERAL`:

> "it guarantees that using the `VK_IMAGE_LAYOUT_GENERAL` layout everywhere possible is
> just as efficient as using the other layouts." —
> [`VK_KHR_unified_image_layouts` appendix][vk-unified]

On hardware with that guarantee, resource-list barriers lose their main remaining
purpose, which is the hinge of the [global-barrier argument](#barriers-resource-lists-vs-global).
The guarantee is not yet universal. Mesa enables it on RADV only for GFX11 (RDNA3) and
later, and not on ANV. The extension's own proposal says image barriers "are still
required for best performance on some hardware, even if both src and dst layouts are
GENERAL" (see [native-apis][native]).
The [Vulkan tree's layout-transition concept][vk-layouts] has the legacy rules.

## Automatic state tracking

**Automatic state tracking** means the RHI records each resource's current state and
emits barriers itself when a command needs a different one. Two variants exist:

- **Eager, per command.** The barrier is decided as the command is recorded:
  [NVRHI][nvrhi], `wgpu` ([wgpu][wgpu]), [Diligent][diligent] in `TRANSITION` mode, and
  [SDL_GPU][sdl] within a pass.
- **Deferred, per graph.** Barriers are derived when a whole frame is known; see
  [render graphs](#render-graphs).

Tracking costs a state lookup per resource use, hash maps and locks, and it breaks down
across threads and for resources indexed bindlessly: a heap index the shader computes is
invisible to the tracker. That is why every bindless-first design ([Daxa][daxa],
[NoGraphicsAPI][nga-impl], [Wicked Engine][wicked]) returns barriers to the application
or to a graph. Measurements are in the [Vulkan tree's wgpu deep-dive][vk-wgpu] and the
[auto-sync concept][vk-autosync] there.

## Render graphs

A **render graph** (frame graph, task graph, RDG) is a per-frame declaration of passes and
the resources each reads and writes. From it a compiler orders passes, derives barriers,
and aliases transient memory. Unreal's RDG, Godot's `RenderingDeviceGraph`, Daxa's
`TaskGraph`, vuk and Granite all build one. A render graph is the layer _above_ a thin RHI
that wins back automatic sync without per-command tracking. Most designs that expose
explicit barriers expect one to exist. See the [Vulkan tree's render-graph
concept][vk-rendergraph].

## Timeline semaphores

A **timeline semaphore** is a 64-bit counter that queues signal and wait on, and that the
CPU can query or wait on. It replaces fences and binary semaphores with one primitive:
Vulkan 1.2 `VK_KHR_timeline_semaphore`, D3D12 `ID3D12Fence`, Metal `MTLSharedEvent`. RHIs
use it for frames in flight, cross-queue ordering, and deferred-destruction retirement.
The blog extends the idea to **split barriers** on 64-bit counters in GPU memory
(`gpuSignalAfter` / `gpuWaitBefore`). The implementation does not expose them, because
Vulkan lacks the configurable comparison operations ([nga-impl][nga-impl]). See the
[Vulkan tree's timeline concept][vk-timeline].

## Transient command buffers

A **transient** (one-shot) command buffer is recorded, submitted once and recycled, as in
Metal and WebGPU. The alternative is a persistent command buffer that can be re-submitted
(Vulkan's default), or a D3D12 bundle. The blog argues that persistent ones "didn’t
provide anything worth using" because the visible set of objects changes every frame.
Most RHIs pool their allocators per frame and per thread, and recycle them when a
timeline value retires.

## Render passes and tile-based GPUs

A **render pass** brackets draws to a fixed set of attachments with load and store
actions. On **tile-based deferred renderers** (TBDR: Apple, Arm Mali, Qualcomm Adreno,
Imagination PowerVR) the pass boundary decides which data moves between on-chip tile
memory and DRAM. A load, store or resolve chosen wrongly costs real bandwidth. Vulkan 1.0
render-pass and subpass objects were retired by dynamic rendering (core 1.3) and local
read (`VK_KHR_dynamic_rendering_local_read`). Every surveyed RHI keeps a begin/end pass
with load and store ops, including No Graphics API, which notes that "the render pass
abstraction doesn’t add notable API complexity". [Filament][filament] shows what a
mobile-first RHI must preserve here.

## Shader cross-compilation

An RHI with several backends needs either one shading language compiled to many IRs, or
one IR translated to many languages. Approaches in the survey:

- HLSL → DXC → DXIL / SPIR-V, plus SPIRV-Cross to MSL: [NVRHI][nvrhi], [Diligent][diligent],
  [Wicked Engine][wicked].
- A house language and its compiler: bgfx `shaderc`, sokol `sokol-shdc`, The Forge FSL.
- WGSL / SPIR-V through naga: [wgpu][wgpu], [blade][blade].
- Slang → SPIR-V and Metal: [NoGraphicsAPI][nga-impl], [Daxa][daxa] (optional).
- SPIR-V / HLSL / MSL bytecode supplied per backend, with `SDL_shadercross` as an optional
  translator: [SDL_GPU][sdl].

Sparkles writes shaders in D, compiles them to SPIR-V with `ldc2-vulkan` through
`shader-compile`, and translates them to GLSL for the raylib arm
([sparkles-baseline][baseline]). Whether that pipeline can express
[GPU pointers](#gpu-pointers-buffer-device-address) and heap indexing decides how far
sparkles can follow No Graphics API. See [shading-languages][sl-concepts].

## Upload paths: ReBAR, UMA, staging

There are three ways CPU data reaches the GPU:

- **Staging.** The CPU writes host-visible memory, and a copy command moves the data to
  device-local memory. This is universal and the only route into GPU-private texture
  layouts (swizzled, DCC-compressed).
- **ReBAR** (Resizable BAR). The whole of VRAM becomes CPU-mappable over PCIe, so the CPU
  writes device-local memory directly. Without it, the CPU-visible device-local window is
  256 MiB. D3D12 exposes it as `D3D12_HEAP_TYPE_GPU_UPLOAD`, Vulkan as a
  `DEVICE_LOCAL | HOST_VISIBLE` memory type.
- **UMA** (unified memory architecture): integrated GPUs, Apple silicon and mobile, where
  all memory is shared.

No Graphics API's `gpuMalloc` returns CPU-mapped GPU memory by default and assumes ReBAR
or UMA. Textures remain on the staging path. [Device memory][spec-memory] in sparkles'
Vulkan spec covers the memory-type side.

## Device loss

**Device loss** (`VK_ERROR_DEVICE_LOST`, `DXGI_ERROR_DEVICE_REMOVED`) invalidates every
object of a device after a GPU hang, a driver reset or the removal of an external GPU. The
application must recreate the device and every resource. RHIs range from no recovery
story (most) to explicit recreation with stale-handle detection. Sparkles' canvas
publishes a `generation()` its clients compare against
([sparkles-baseline][baseline]). On Android, surface loss on pause is a related lifecycle
event, as are D3D11-era "lost" states.

## Hardware baseline

A **hardware baseline** (min spec) is the oldest hardware an RHI promises to run on.
Raising it is how a design sheds abstraction:

| Floor                                                 | What it enables                                    | Example design                                   |
| ----------------------------------------------------- | -------------------------------------------------- | ------------------------------------------------ |
| GL ES 3.0 / WebGL 2 / D3D11                           | Slots, no compute guarantees                       | [sokol_gfx][sokol], [bgfx][bgfx]                 |
| Vulkan 1.0 / D3D12 / Metal 2 (2015–2017)              | Explicit sync, descriptor sets, PSOs               | [NRI][nri], [NVRHI][nvrhi], [Diligent][diligent] |
| WebGPU core / compat                                  | Bind groups, implicit sync, validation             | [WebGPU][webgpu], `wgpu`                         |
| Vulkan 1.2–1.3 + descriptor indexing + BDA            | Bindless, pointers, dynamic rendering              | [Daxa][daxa], [Wicked Engine][wicked]            |
| Vulkan 1.4 + `VK_EXT_descriptor_heap` + mesh; Metal 4 | Root arguments, heap-only binding, global barriers | [NoGraphicsAPI][nga-impl]                        |

The higher floors exclude hardware and software that sparkles runs on today: MoltenVK,
lavapipe and older Android drivers. [native-apis][native] has the per-extension
coverage, and the [comparison][cmp-floor] weighs it.

## Sources

- [No Graphics API][nga-blog] — Sebastian Aaltonen, December 16, 2025.
- Vulkan registry appendices, [`KhronosGroup/Vulkan-Docs`][vk-docs] at `a8b088a3`:
  [`VK_EXT_descriptor_heap`][vk-heap], [`VK_KHR_unified_image_layouts`][vk-unified],
  [`VK_KHR_device_address_commands`][vk-dac], [`VK_KHR_buffer_device_address`][vk-bda].
- The sibling trees: [Vulkan concepts][vk-concepts], [shading-languages
  concepts][sl-concepts], [window-system-integration][wsi].

<!-- References -->

[nga]: ./no-graphics-api/
[nga-impl]: ./no-graphics-api/implementation.md
[nga-tex]: ./no-graphics-api/#binding-model
[nga-blog]: https://sebastianaaltonen.com/blog/no-graphics-api/
[native]: ./native-apis.md
[catalog]: ./index.md#master-catalog
[cmp-overhead]: ./comparison.md#overhead
[cmp-sync]: ./comparison.md#synchronization
[cmp-floor]: ./comparison.md#hardware-floor
[baseline]: ./sparkles-baseline.md
[webgpu]: ./webgpu.md
[wgpu]: ./wgpu.md
[nri]: ./nri.md
[nvrhi]: ./nvrhi.md
[forge]: ./the-forge.md
[blade]: ./blade.md
[daxa]: ./daxa.md
[diligent]: ./diligent.md
[sdl]: ./sdl-gpu.md
[llgl]: ./llgl.md
[sokol]: ./sokol-gfx.md
[bgfx]: ./bgfx.md
[unreal]: ./unreal-rhi.md
[godot]: ./godot-rendering-device.md
[filament]: ./filament-backend.md
[wicked]: ./wicked-engine.md
[spec-memory]: ../../specs/vulkan/memory.md
[vk-concepts]: ../vulkan/concepts.md
[vk-bindless]: ../vulkan/concepts.md#bindless-descriptors
[vk-barriers]: ../vulkan/concepts.md#pipeline-barriers
[vk-layouts]: ../vulkan/concepts.md#image-layout-transitions
[vk-rendergraph]: ../vulkan/concepts.md#render-graph--task-graph--frame-graph
[vk-autosync]: ../vulkan/concepts.md#auto-sync-via-per-resource-usage-tracking
[vk-timeline]: ../vulkan/concepts.md#timeline-semaphores
[vk-wgpu]: ../vulkan/rust-wgpu.md
[sl-concepts]: ../shading-languages/concepts.md
[sl-slang]: ../shading-languages/slang.md
[wsi]: ../window-system-integration/
[vk-docs]: https://github.com/KhronosGroup/Vulkan-Docs/tree/a8b088a3fae12c8575407ea90c7c09bd653db923
[vk-heap]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_EXT_descriptor_heap.adoc
[vk-unified]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_unified_image_layouts.adoc
[vk-dac]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_device_address_commands.adoc
[vk-bda]: https://github.com/KhronosGroup/Vulkan-Docs/blob/a8b088a3fae12c8575407ea90c7c09bd653db923/appendices/VK_KHR_buffer_device_address.adoc
