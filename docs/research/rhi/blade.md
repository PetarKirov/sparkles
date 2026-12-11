# blade-graphics (Rust)

The leanest shipping cross-API layer in this survey and the closest _existing_ relative of
[No Graphics API][nga]'s barrier model: no resource states, every Vulkan image in `GENERAL`, one
global barrier per pass boundary — but still a slot-and-struct binding model with no GPU pointers.

| Field             | Value                                                                                                                                                  |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Language          | Rust (edition 2024, MSRV 1.92)                                                                                                                         |
| License           | MIT                                                                                                                                                    |
| Repository        | [kvark/blade][tree] (crate `blade-graphics` 0.9.0, plus `blade-render`, `blade-egui`, `blade-engine`, …)                                               |
| Documentation     | [`motivation.md`][motivation] · [`FAQ.md`][faq] · [`performance.md`][perf] · [`docs/synchronization.md`][sync-md] · [arXiv 2607.26506][paper]          |
| Key authors       | Dzmitry Malyshau (kvark), wgpu's original lead                                                                                                         |
| Category          | `thin cross-API layer` ([tiers][c-tiers]) — explicit but _coarse_ sync; no per-resource tracking                                                       |
| Backends          | Vulkan (via `ash`), Metal (via `objc2-metal`), GLES 3 / WebGL2; one compiled per target, no runtime dispatch; OpenXR on Vulkan                         |
| Hardware floor    | Vulkan ≥ 1.1 + timeline semaphores, dynamic rendering, descriptor update templates; Metal on macOS/iOS (ray query: macOS 13 / iOS 16); WebGL2 / GLES 3 |
| Revision surveyed | [`3a7be75e412b731d630f0a6ec0409472ccc06345`][tree] (December 7, 2026)                                                                                  |

> [!NOTE]
> The Vulkan-wrapper deep-dive [blade (Rust)][vk-blade] already covers blade's sync model, handle
> lifetime, bunnymark numbers, the GPU crash handler, and Zed's adoption and February 2026 removal
> of it. This page does not repeat that material. It reads blade as an **API design** and sets it
> against [No Graphics API][nga] (NGA) point by point, and it covers what has changed since that
> page's revision: the pass-kind-derived barrier scopes, `manual_barriers`, the Metal argument tables
> and the July 2026 [cross-vendor barrier study][paper] that measures blade's sync model.

---

## Overview

### What it solves

blade is aimed at developers who want an explicit, low-overhead GPU layer without the verbosity of
raw Vulkan or the safety and portability tax of [wgpu][wgpu]. Its [motivation][motivation] states
the target hardware explicitly, as NGA does: _"designed specifically for mid to high range hardware
and modern APIs"_. Above `blade-graphics` sit `blade-render` (a ray-query path tracer and
rasterizer), `blade-egui`, `blade-asset` and `blade-engine` ([`docs/README.md`][readme]). blade-graphics is the
part this survey studies.

### Design philosophy

The one-paragraph statement of the model, from [`motivation.md`][motivation-states]:

> _"Resource states do not exist. The API is built on an assumption that the driver knows better
> how to track resource states, and so our API doesn't need to care about this. The only command
> exposed is a catch-all barrier."_

and of binding ([`motivation.md`][motivation-bind]):

> _"Bindings are pushed directly to command encoders. This is similar to Metal Argument Buffers.
> There are no descriptor sets or pools. You take a structure and push it to the state. This
> structure includes any uniform data directly. Changing a pipeline invalidates all bindings, just
> like in DX12."_

Safety is explicitly secondary (_"Expects users to rely on native API's validation and tooling"_),
and the codebase is meant to be vendored and edited (_"Blade expects to be vendored in and modified
according to the needs of a user"_, [`motivation.md`][motivation-usage]).

The 2026 [synchronization guide][sync-md] narrows the claim. The RHI owns no resource knowledge, and
an engine-level graph owns all of it:

> _"Blade deliberately does not reconstruct a state machine for every buffer, texture, or
> subresource. […] resource-dependency knowledge must live in the application or its render
> graph."_

**Relation to NGA.** Both designs start from the same claim: modern drivers and GPUs do not need
per-resource barriers or layouts, so the API should not ask for them. They part ways on _data_. NGA
deletes the binding model entirely (a 64-bit root pointer, a global texture heap). blade keeps a
binding model and makes it pleasant: reflected structs bound by name, with descriptor sets created
on the fly. blade is roughly "NGA's sync, WebGPU's data model, minus the validation".

---

## How it works

The public surface is one crate root, [`blade-graphics/src/lib.rs`][lib] (descriptor structs,
enums, `Capabilities`, `ResourceArray`, `ShaderData`), and a trait file,
[`src/traits.rs`][traits] (`ResourceDevice`, `ShaderDevice`, `CommandDevice`, `CommandEncoder`,
`TransferEncoder`, `AccelerationStructureEncoder`, `PipelineEncoder`, …). A `cfg_attr(path = …)`
in [`lib.rs`][lib-hal] picks exactly one of `src/vulkan/`, `src/metal/` or `src/gles/` as the
private `hal` module and re-exports it, so `Context`, `Buffer` and `CommandEncoder` are concrete
types with no generics or trait objects. The shaders are WGSL, parsed by [naga][naga].

A complete compute dispatch, from [`examples/matmul/main.rs`][matmul] (abridged):

```rust
#[derive(blade_macros::ShaderData)]
struct MatmulData {
    matrix_a: gpu::BufferPiece,
    matrix_b: gpu::BufferPiece,
    matrix_c: gpu::BufferPiece,
    params: gpu::BufferPiece,
}

let context = unsafe { gpu::Context::init(gpu::ContextDesc { validation: cfg!(debug_assertions), ..Default::default() }) }
    .expect("Failed to init GPU context");
let shader = context.create_shader(gpu::ShaderDesc { source: &source, naga_module: None });
let mut pipeline = context.create_compute_pipeline(gpu::ComputePipelineDesc {
    name: "matmul",
    data_layouts: &[&MatmulData::layout()],
    compute: shader.at("main"),
    full_subgroup_size: None,
});
let buf_a = context.create_buffer(gpu::BufferDesc { name: "matrix_a", size: a_bytes.len() as u64, memory: gpu::Memory::Shared });
// … buf_b, buf_c, buf_params likewise; filled through buf_a.data() (a mapped *mut u8)
let mut encoder = context.create_command_encoder(gpu::CommandEncoderDesc { name: "matmul", buffer_count: 1, manual_barriers: false });
encoder.start();
{
    let mut pass = encoder.compute("matmul");          // pass boundary: automatic global barrier
    let mut pe = pass.with(&pipeline);
    pe.bind(0, &MatmulData { matrix_a: buf_a.into(), matrix_b: buf_b.into(), matrix_c: buf_c.into(), params: buf_params.into() });
    pe.dispatch([M / tile, N / tile, 1]);
}
let sp = context.submit(&mut encoder);                  // timeline-semaphore SyncPoint
let _ = context.wait_for(&sp, !0);
```

The matching WGSL ([`examples/matmul/matmul.wgsl`][matmul-wgsl]) declares
`var<storage, read> matrix_a: array<…>;` with **no `@group`/`@binding` attributes**. The pipeline
matches the global's name `matrix_a` to the struct field `matrix_a` and assigns bindings itself
([`shader.rs` `fill_resource_bindings`][shader-fill]).

Compare NGA's dispatch: `gpuDispatch(commandBuffer, data.gpu, uvec3(128, 1, 1))`, where `data` is a
CPU-written struct of GPU pointers ([NGA blog summary][nga]). blade's `MatmulData` plays the same
role, a struct of everything the kernel needs. But its fields are `BufferPiece` handles, which the
backend turns into descriptors, not 64-bit addresses the shader dereferences.

---

## Resources and memory

- **Buffers are object + offset, not pointers.** `BufferPiece { buffer, offset }` is the unit of
  binding and copying ([`lib.rs`][lib-bufpiece]). The Vulkan backend sets
  `SHADER_DEVICE_ADDRESS` on every buffer when the device supports it
  ([`vulkan/resource.rs`][vk-create-buffer]), but only for acceleration-structure inputs. WGSL has no
  device pointers, so no address ever reaches a shader. On the
  [GPU-pointers][c-bda] axis blade is at the opposite end from NGA.
- **No buffer usage flags.** `BufferDesc` is `{ name, size, memory }` and nothing else. Vulkan
  ORs every usage (`TRANSFER_SRC|DST`, `STORAGE`, `INDEX`, `VERTEX`, `INDIRECT`, `UNIFORM`) into
  every buffer ([`vulkan/resource.rs`][vk-create-buffer]). This is NGA's "memory is memory" stance
  in practice: the user never declares a buffer's role. Textures do keep a `TextureUsage`.
- **Memory profiles, not heaps.** `Memory::{Device, DeviceTransient, Shared, Download, Upload,
External(..)}` ([`lib.rs`][lib-memory]). Vulkan sub-allocates through `gpu-alloc`, keyed by
  usage flags ([`vulkan/resource.rs`][vk-mem-flags]). Metal maps `Shared`/`Download` to
  `StorageModeShared`, `Upload` to shared plus write-combined, and `Device` to private
  ([`metal/resource.rs`][mtl-resource]). There are no user heaps, placed resources or aliasing.
  `DeviceTransient` is only a hint. This is NGA's `gpuMalloc(bytes, MEMORY)` profile idea without
  the pointer it returns.
- **Mapping is persistent and raw.** `Buffer::data()` returns a `*mut u8` for host-visible memory;
  `BufferPiece::data()` adds the offset with a debug bounds assert ([`lib.rs`][lib-bufpiece]). An
  upload is `copy_nonoverlapping` into a `Shared` buffer (the matmul example). On ReBAR/UMA that
  is exactly NGA's [upload path][c-upload]. On discrete GPUs without ReBAR, `Shared` lands in
  whatever `gpu-alloc` chooses for `HOST_ACCESS | FAST_DEVICE_ACCESS`. blade does not report which,
  so the user cannot tell whether reads are coming across PCIe.
- **External memory** is first-class (`ExternalMemorySource::{Fd, Dma, Win32, Win32KMT,
HostAllocation}`, [`lib.rs`][lib-memory]), which NGA's blog post does not address.
- **Textures** are created from a `TextureDesc` (format, extent, layers, mips, samples, dimension,
  usage) and need one `init_texture` call on an encoder. That call is the only
  `UNDEFINED → GENERAL` transition the texture ever gets ([`vulkan/command.rs`][vk-init-texture]).
  NGA splits creation into `gpuTextureSizeAlign` plus `gpuCreateTexture(desc, ptrGpu)` placed in
  user memory. blade has no placement.

## Binding model

blade's [binding model][c-binding] is **push a struct of bindables per group**:

- A struct deriving `ShaderData` ([`blade-macros`][macros]) produces a `ShaderDataLayout`, a list
  of `(&'static str, ShaderBinding)`, with `ShaderBinding::{Texture, Sampler, Buffer, Plain {size},
AccelerationStructure, *Array {count}}` ([`lib.rs`][lib-shaderbinding]). Any `bytemuck::Pod`
  field is `Plain` (inline uniform data, at most `limits::PLAIN_DATA_SIZE` = 256 bytes per pipeline,
  [`lib.rs`][lib-limits]).
- **Name-based reflection.** At pipeline creation naga reflects the WGSL module, and each used
  global is matched _by name_ against the layouts. Type mismatches panic
  ([`shader.rs`][shader-fill]). No binding numbers are written on either side.
- **Vulkan:** each group becomes a descriptor set layout with a `VkDescriptorUpdateTemplate`.
  `Plain` data becomes an `INLINE_UNIFORM_BLOCK` when it fits the device limit and a UBO otherwise
  ([`vulkan/pipeline.rs`][vk-plain]). Each `bind()` **allocates a fresh descriptor set** from the
  command buffer's pool, fills it through the template, and binds it
  ([`vulkan/command.rs`][vk-bind]).
- **Metal:** each field becomes a direct `setBuffer`/`setTexture`/`setBytes`. Binding _arrays_
  become an **argument table**: blade gathers `gpuResourceID()` (textures) or
  `gpuAddress() + offset` (buffers) into a vector, writes it with `setBytes`, and calls
  `useResource` for each element ([`metal/command.rs`][mtl-bind]). This needs argument buffers
  tier 2 and macOS 13 / iOS 16 ([`metal/mod.rs`][mtl-caps]).
- **[Bindless][c-bindless]** is the const-generic `ResourceArray<T, N>` (`TextureArray<N>`,
  `BufferArray<N>`, `AccelerationStructureArray<N>`) with `alloc`/`free` slot management
  ([`lib.rs`][lib-resarray]). `blade-render` keeps its whole scene's vertex buffers, index buffers
  and textures in three 8192-entry arrays (`MAX_RESOURCES`,
  [`blade-render/src/render/mod.rs`][render-mod]). Ray tracing pushes the binding model this far.

**Against NGA.** NGA's thesis is that the root argument should be one pointer, and every texture a
32-bit index into one global heap. blade has neither. Its bindless arrays are per-bind tables that
get re-materialized on every `bind()`. On Metal blade builds exactly the per-texture 64-bit handle
table that the NGA post criticizes Metal 4 for (_"The user has to write a 64-bit texture handle for
each texture separately"_). In blade that table is rebuilt from the `ResourceArray` on each bind.
The price of name-based convenience is CPU work on every bind, and it is the main reason for
blade's draw-rate ceiling ([Overhead](#overhead)).

## Pipelines and shaders

- **PSO contents.** `RenderPipelineDesc` holds data layouts, a vertex `ShaderFunction`, optional
  vertex fetches, `PrimitiveState`, optional depth-stencil, an optional fragment function, color
  target formats and blend, and `MultisampleState` ([`lib.rs`][lib-renderpipe]). Depth-stencil and
  blend are baked in. NGA splits depth-stencil out as a separate dynamic object.
- **Dynamic state** is just viewport, scissor, blend constants and stencil reference
  ([`vulkan/pipeline.rs`][vk-dynamic]), which is a Vulkan 1.0-level set. Render passes use
  `VK_KHR_dynamic_rendering`, so there are no render-pass objects or framebuffers.
- **No pipeline cache.** Pipelines are created with `vk::PipelineCache::null()`
  ([`vulkan/pipeline.rs`][vk-nocache]). There is also no hashing or deduplication of pipelines. The
  [PSO explosion][c-pso] is the user's problem, and the [FAQ][faq] pushes toward fewer, larger
  pipelines ("the megashader alley").
- **Shader path.** WGSL (or a prebuilt `naga::Module`) goes through naga to SPIR-V on Vulkan, MSL
  on Metal, or GLSL ES on GLES, compiled at **pipeline-creation** time, because bindings are
  decided only then. Since the 2026 changes each stage is built from a module reduced to its entry
  point ([`CHANGELOG.md`][changelog]). The shader IR is naga's. naga extensions
  (`wgpu_cooperative_matrix`, `bf16`, ray queries) are what make the matmul and RT samples possible
  ([shader cross-compilation][c-xc], [naga][naga]).
- **Specialization** comes from WGSL `override`s, set through `ShaderFunction::constants`
  (`naga::back::PipelineConstants`). NGA's static-constants struct, by contrast, can carry GPU
  pointers. blade's overrides are scalars only.

## Synchronization

The Vulkan model is documented in [`docs/synchronization.md`][sync-md] and the code in
[`vulkan/command.rs`][vk-scopes]:

- **Global barriers only** ([concept][c-barriers]). Opening any pass (`compute`, `render`,
  `transfer`, `acceleration_structure`) emits one `VkMemoryBarrier`; no resource is ever named.
- **Derived stage/access scope (new in 0.9).** The encoder keeps a `PassKinds` bitmask of the
  producers recorded since the last barrier. The source scope is the union of their kinds (compute
  → `COMPUTE_SHADER`/`SHADER_WRITE`, render → `ALL_GRAPHICS`/attachment and shader writes, transfer,
  AS build). The destination scope comes from the kind of the pass being opened
  ([`source_scope`/`destination_scope`/`producer_scope`][vk-scopes]). The guide calls this
  _"aggregate access tracking, not resource tracking. It stores no resource identity, range,
  layout, lifetime, or dependency edge"_ ([`synchronization.md`][sync-md]).
- **`manual_barriers`** (`CommandEncoderDesc`, [`lib.rs`][lib-encdesc], blade PR 355, merged June
  10, 2026) turns the automatic boundary barriers off. The user calls `encoder.barrier()` at
  dependency cuts instead. Its source scope is still derived, and its destination stays
  `ALL_COMMANDS` because the next consumer is not yet known ([`vulkan/command.rs`][vk-barrier]).
- **[Image layouts][c-layouts]:** `GENERAL` for life, except presentation and XR swapchain images.
  `VK_KHR_unified_image_layouts` is enabled when the driver offers it
  ([`vulkan/init.rs`][vk-unified]).
- **Queues and fences:** one queue, one [timeline semaphore][c-timeline]; `submit` returns a
  `SyncPoint` and `wait_for(&sp, timeout_ms)` returns `Result<bool, DeviceError>`
  ([`traits.rs`][traits]). There is no multi-queue, async compute, split barrier or GPU-GPU
  signal API.
- **Metal is not tracking-free.** blade relies on Metal's default hazard tracking.
  `manual_barriers` does nothing there and the backend emits no inter-pass sync of its own (the
  [paper][paper], §3: _"On Metal the tracking has moved into the framework, not disappeared"_). GLES
  uses `glMemoryBarrier` ([`gles/command.rs`][gles-barrier]).
- **No [render graph][c-rg]** inside blade-graphics. The guide sends partially dependent DAGs to
  _"a resource-aware graph or a tracked API"_.

**This is NGA's barrier, built by inference instead of by declaration.** NGA proposes
`gpuBarrier(cb, STAGE before, STAGE after, HAZARD_FLAGS)` with no resource list, and the
[NGA implementation][nga-impl] exposes `barrier(cb, Stage before, Access before_access, Stage after,
Access after_access)` ([`NoGraphicsAPI.hpp`][nga-hpp]). blade emits the same kind of
global stage+access barrier, but it _derives_ the masks from pass kinds rather than asking the user
for them. The trade-off runs both ways:

| Aspect                | NGA                                                   | blade                                                                |
| --------------------- | ----------------------------------------------------- | -------------------------------------------------------------------- |
| Who places barriers   | User, at every hazard                                 | Automatic at every pass boundary; user only with `manual_barriers`   |
| Who chooses the scope | User (stage masks + hazard flags)                     | Derived from pass kinds; manual destination is always `ALL_COMMANDS` |
| Failure mode          | Missing barrier means a silent race                   | Too many barriers serialize independent passes (sound but slow)      |
| Split barriers        | `gpuSignalAfter`/`gpuWaitBefore` on 64-bit GPU memory | None                                                                 |
| Layouts               | None (unified)                                        | `GENERAL` everywhere; unified layouts enabled if offered             |
| Indirect hazard       | `HAZARD_DRAW_ARGUMENTS` flag                          | Covered: the compute/render destination includes `DRAW_INDIRECT`     |

### Measured evidence on the shared premise

The [July 2026 study][paper] (repository copy: [`docs/global-pass-barriers.pdf`][paper-pdf]) is the
only cross-vendor measurement in this survey of "global barriers, `GENERAL` layouts, no resource
tracking". The premise is shared with NGA, so its findings bear on NGA as much as on blade:

- **Placement matters more than precision.** Dropping 15 redundant barriers between 16
  independent compute passes cut GPU span by 29.3 % on an RTX 5070 and 32.3 % on an RX 7900 XT. In
  independent render passes it cut 32.4 % and 7.3 %, but on a Radeon 780M iGPU it _increased_ span
  by 42.4 % at 32 passes. The paper's verdict: _"removing redundant barriers is not a free
  optimization"_.
- **Narrowing scope by pass kind** (no resources involved) saved 5.0 % on an NVIDIA graphics chain
  and 6.7 % on an AMD compute chain. No AMD render cell resolved.
- **Driver mechanics (RADV source).** A global barrier is _more_ pessimistic than an image-scoped
  one carrying the same masks. RADV always adds `FLUSH_AND_INV_CB_META`/`DB_META` because no image
  is named, and its L2-coherence shortcut needs an image. On GFX10+ RADV then elides the
  destination L2 invalidations when nothing incoherent is dirty. `GENERAL` keeps DCC on GFX10+
  (RDNA) but **loses it on GFX9 and earlier**, and **disables FMASK compression unconditionally**
  for MSAA colour.
- **No tile-based GPU was measured** (no Adreno, Mali or PowerVR). The only TBDR, Apple M3, was
  measured through Metal's own tracker. The paper calls this _"the most consequential gap in the
  platform set"_.

## Commands and submission

- **Encoders are reusable rings.** `CommandEncoderDesc::buffer_count` sets how many native command
  buffers the encoder rotates through, for example 2 (one recording, one in flight). `start()`
  resets the next one ([`lib.rs`][lib-encdesc]). This is a persistent object, unlike NGA's
  [transient][c-transient] `gpuStartCommandRecording(queue)`, though in use it behaves like one.
- **Scoped pass encoders.** `encoder.compute(label)` / `.render(label, RenderTargetSet)` /
  `.transfer(label)` / `.acceleration_structure(label)` return pass encoders that borrow `&mut`;
  `.with(&pipeline)` returns a pipeline encoder. Rebinding happens on every pipeline change. Passes
  are capped at `limits::PASS_COUNT` = 1234 per encoder ([`lib.rs`][lib-limits]).
- **Render passes** are `RenderTargetSet { colors, depth_stencil }`, each with an `InitOp`
  (`Load`/`Clear`/`DontCare`) and a `FinishOp` (`Store`/`Discard`/`ResolveTo`/`Ignore`)
  ([`lib.rs`][lib-rendertarget]), mapped to dynamic rendering. This is about as minimal as NGA's
  `gpuBeginRenderPass(desc)`, except that a pass boundary here also implies a barrier.
  [Tile-based][c-tbdr] load/store ops are expressible, subpasses and framebuffer fetch are not.
- **Indirect.** `dispatch_indirect`, `draw_indirect` and `draw_indexed_indirect` exist
  ([`traits.rs`][traits]); multi-draw-indirect, draw-count buffers, mesh shaders and device-generated
  commands do not. On GPU-driven work blade is well behind NGA's
  `gpuDrawIndexedInstancedIndirectMulti`.
- **Multithreading.** Handles are `Send + Sync + Copy`. Recording uses `&mut` on one encoder, so
  parallel recording means several encoders and several `submit`s on the single queue. There is no
  secondary command buffer or bundle.
- **Ray tracing** is in the portable API: `AccelerationStructureEncoder::{build_bottom_level,
update_bottom_level, build_top_level}` plus ray queries in WGSL, on Vulkan and Metal
  ([`traits.rs`][traits], [`CHANGELOG.md`][changelog]). `blade-render` builds a path tracer with an
  SVGF denoiser on top. NGA's prototype has no ray tracing.

## Presentation and device lifecycle

- **Surfaces.** `Context::create_surface(window)` takes a `raw-window-handle` 0.6 window;
  `SurfaceConfig { size, usage, display_sync: Block|Recent|Tear, color_space, transparent,
allow_exclusive_full_screen }` ([`lib.rs`][lib-surface]). Frames are acquired from the surface
  and handed to `encoder.present(frame)` or `present_with_damage(frame, rects)`, which maps to
  `VK_KHR_incremental_present` or EGL swap-with-damage ([`traits.rs`][traits]). Acquire/present
  semaphores are internal.
- **XR.** OpenXR swapchains, multi-layer frames and Quest passthrough
  ([`CHANGELOG.md`][changelog]). No other RHI in this survey covers XR at this level.
- **[Device loss][c-devloss].** `wait_for` reports `DeviceError::DeviceLost`
  ([`vulkan/mod.rs`][vk-devlost]). Under validation, a failed submit is decoded by the
  buffer-marker crash handler (see [the Vulkan page][vk-blade]). There is no recovery path: the
  motivation states _"Blade doesn't expect any recovery"_, so the app has to tear down and re-init
  the `Context`.
- **Headless.** `ContextDesc::presentation: false` initializes without a WSI. The GLES backend
  falls back to a surfaceless EGL display in CI ([`blade-graphics/README.md`][gfx-readme]).
  `DeviceInformation` flags software adapters (_"If this is something like llvmpipe, not a real
  GPU"_, [`lib.rs`][lib]).

## Portability and hardware floor

- **Backends:** Vulkan on Linux/Windows/Android, Metal on macOS/iOS, GLES 3 on the web (WebGL2) or
  anywhere with `--cfg gles` (ANGLE included) ([`blade-graphics/README.md`][gfx-readme]). There is
  no D3D12, and the [motivation][motivation] says _"There is no DX12 support planned"_. Windows
  runs Vulkan.
- **Vulkan floor:** API 1.1 at minimum ([`vulkan/init.rs`][vk-init-ver]). The required extensions
  are `VK_KHR_descriptor_update_template`, `VK_KHR_timeline_semaphore` and
  `VK_KHR_dynamic_rendering` (all "supported in software by the driver on any underlying
  architecture", per the README). Buffer device address, inline uniform blocks, unified layouts,
  ray query, cooperative matrix (including `VK_NV_cooperative_matrix2`), float atomics and
  subgroup-size control are all optional and reported through `Capabilities`
  ([`lib.rs`][lib-caps]). This [hardware baseline][c-hw] is far lower than NGA's
  Turing/RDNA2/M1-class floor. blade needs no bindless hardware for its core path.
- **Metal floor:** binding arrays need argument buffers tier 2 and macOS 13 / iOS 16. Ray query
  needs Apple6 (all stages) or Mac2/Metal3 (compute only). Device-memory fences need Apple7 and
  macOS 15 ([`metal/mod.rs`][mtl-caps]). WGSL `arrayLength` is unsupported on Metal (README).
- **Mobile tilers:** Vulkan on Android (Quest 3/3S is tested via OpenXR). Pass-boundary global
  barriers can force tile flushes, and the paper explicitly did not measure any tiler.
- **Software rasterizers:** lavapipe is supported (the changelog records
  _"vk: make us compatible with Mesa's LavaPipe"_, and [`tests/snapshot.rs`][snapshot] runs GPU
  snapshots on it locally). GPU tests are `#[ignore]` and not run in the project's CI
  ([`check.yaml`][ci]).

## Tooling and validation

blade has no validation layer of its own. `ContextDesc::validation` loads
`VK_LAYER_KHRONOS_validation` (shipped `vk_layer_settings.txt` at the repo root), names every object
with `VK_EXT_debug_utils`, labels passes, and arms the AMD buffer-marker crash handler (details:
[Vulkan page][vk-blade]). `ContextDesc::capture` enables RenderDoc/Xcode capture and
compiler pipeline statistics, and `ContextDesc::timing` gives per-pass GPU timestamps
([`lib.rs`][lib-ctxdesc]). Shader errors are caught early: naga validates every module against the
device's `Capabilities` before backend compilation and prints `codespan` diagnostics
([`shader.rs`][shader]). Because every pass is separated by a full barrier, synchronization
validation has almost nothing to report in default mode; under `manual_barriers` it is the only
safety net.

## Overhead

- **Host recording.** In the [paper][paper]'s matched 16-pass workloads, wgpu's record-and-submit
  cost was higher in every cell (ratios 1.3–5.9×). On the RX 7900 XT it was 56.2 µs against
  10.6 µs for blade. Each extra redundant global barrier cost blade's host 0.74 µs (compute) or
  0.58 µs (graphics). The paper is explicit that this gap _"cannot be attributed to tracking
  alone"_. It bundles validation, lifetime management and bind-group resolution.
- **Per-draw CPU.** Descriptor-set allocation and template update on every `bind()`, with a full
  rebind on pipeline change, cap the bunnymark at about 18–23K dynamic draws against wgpu-hal's
  60K ([`performance.md`][perf]). The [FAQ][faq] advises against blade above 10K draw calls.
  NGA's root-pointer design sets no such ceiling, because a draw writes one 64-bit argument.
- **No hashing, no ref-counting.** There is no pipeline cache, no descriptor or bind-group cache,
  and no `Arc`; handles are `Copy` structs.
- **GPU side.** Automatic boundaries serialize independent passes. The paper measured up to a
  third of GPU span going to redundant barriers in independent workloads.

## API surface and ergonomics

- **Size.** `wc -l blade-graphics/src/lib.rs blade-graphics/src/traits.rs` → 1,694 + 204 =
  **1,898 lines** of public definitions, docs included. The whole crate (`wc -l
blade-graphics/src/*.rs blade-graphics/src/*/*.rs`) is 21,517 lines across three backends and XR:
  Vulkan ≈ 9.2K, GLES ≈ 5.2K, Metal ≈ 3.4K. That is an order of magnitude above NGA's
  150-line prototype header and below Vulkan's ≈ 20K-line header.
- **Handle model.** Resources are `Copy + Hash + PartialEq` value structs (raw native handle plus
  a little metadata). Destruction is explicit and immediate, with no deferred-free queue: the user
  orders `destroy_*` after `wait_for` on the right `SyncPoint`. NGA has the same discipline, with
  `gpuFree` and no tracking.
- **Rust-only.** blade has no C ABI. The API relies on a proc-macro derive (`ShaderData`, `Vertex`),
  const generics (`ResourceArray<T, N>`), borrow-scoped encoders and `cfg`-selected concrete types.
  A D program could bind to blade only through a hand-written C shim crate, which would lose the
  derive and the name-keyed reflection that are the ergonomic point. For D, blade is a design to
  copy, not a library to link.
- **WGSL-centric.** Shaders must be WGSL or a `naga::Module`. A pre-compiled SPIR-V blob (such as
  sparkles' D → SPIR-V output) would need naga's SPIR-V front end, which blade does not wire up.

---

## Strengths

- **Takes NGA's sync thesis to production**, with publicly measured data: no per-resource state, `GENERAL`
  layouts, global barriers, on four vendors' hardware ([paper][paper]). It is the best available
  evidence of where that thesis holds and where it does not.
- **Sound by default.** Automatic boundary barriers can over-synchronize but never under-synchronize
  across passes. NGA's user-placed barriers can do both.
- **Scope without resources.** Pass-kind derivation narrows stage/access masks at zero API cost,
  which an NGA-style RHI could adopt as a default.
- **Ergonomic binding.** Reflected, name-matched structs remove the binding-number bookkeeping that
  plagues raw Vulkan and WebGPU. `MatmulData` is as readable as NGA's root struct.
- **No buffer usage flags** and plain memory profiles, close to NGA's memory model on the host side.
- **Broad coverage for its size:** ray queries, cooperative matrices, external memory, XR and WebGL2
  in about 21.5K lines.
- **Low floor.** It runs on Vulkan 1.1-class drivers, lavapipe and WebGL2, where NGA cannot.

## Weaknesses

- **Unsafe, with nothing in its place.** A use-after-destroy, an in-pass hazard or a wrong manual
  barrier is silent UB, and the only nets are the Khronos layers.
- **The binding model is the cost centre.** Building a descriptor set per bind plus a full rebind
  per pipeline caps draw rates at roughly a third of wgpu-hal's. Bindless arrays are rebuilt for
  every bind, not resident in a heap.
- **No GPU pointers, no global heap.** These are the two NGA features that make GPU-driven rendering
  cheap.
- **Single queue, no split barriers**, no multi-draw-indirect, no mesh shaders, no pipeline cache.
- **Global barriers misfire** on some hardware (the 780M regression, MSAA FMASK loss under
  `GENERAL`, GFX9 DCC loss), and tilers are unmeasured.
- **Docs drift.** [`motivation.md`][motivation] still lists `VK_KHR_push_descriptor` and
  `VK_EXT_inline_uniform_block` as required, and multisampling as a feature that may be
  omitted. The [FAQ][faq] says there is no OpenGL or web backend. All three statements are
  contradicted by the current code (pool-allocated sets, optional inline uniforms,
  `MultisampleState`, a GLES/WebGL2 backend).
- **Rust-only, vendor-and-modify**, 0.x versions, essentially one author. Zed, its biggest adopter,
  left in February 2026 ([Vulkan page][vk-blade]).

## Key design decisions and trade-offs

| Decision                                                        | Rationale                                                   | Trade-off                                                                                       |
| --------------------------------------------------------------- | ----------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| No resource states; global barrier at each pass boundary        | "The driver knows better"; no per-command tracking cost     | Independent passes serialize; on some GPUs removing barriers hurts too                          |
| Derive barrier scope from pass kinds (0.9)                      | Narrows masks with no resource identity and no API change   | Destination of a manual barrier stays `ALL_COMMANDS`; gains are small (5–7 %) and cell-specific |
| `manual_barriers` as an encoder-level opt-out                   | Lets an engine graph place dependency cuts                  | Correctness moves to the user, with no hazard checking                                          |
| `GENERAL` layout for all images                                 | Deletes transitions; validated on RDNA by RADV source       | MSAA loses FMASK; pre-RDNA AMD loses DCC; some tilers unmeasured                                |
| Name-keyed `ShaderData` structs, sets created per bind          | No binding numbers, no pools/layout caching for the user    | CPU cost per bind; ~18–23K dynamic draws ceiling                                                |
| Buffers as `BufferPiece` objects, never shader-visible pointers | Works on WGSL, WebGL2, Vulkan 1.1 and Metal alike           | No pointer-chasing data structures; bindless only via fixed-size arrays                         |
| One usage-agnostic buffer type, memory chosen by profile        | Removes usage-flag bookkeeping                              | Can't express aliasing/placement; profile→heap mapping is opaque                                |
| WGSL + naga, compiled at pipeline creation                      | One shader source for three backends; bindings decided late | Pipeline creation pays for translation; no pipeline cache; no foreign SPIR-V                    |
| Single queue + timeline `SyncPoint`                             | CPU–GPU sync is a counter compare                           | No async compute/copy, no GPU–GPU split signalling                                              |
| Compile-time backend selection, vendored code                   | Zero dispatch cost; users patch internals                   | Weak API stability; no C ABI for other languages                                                |

## Relevance to sparkles

sparkles' `libs/ui-vulkan` is a 2D canvas renderer: a few passes per frame, chained rather than
independent, on lavapipe in CI and on Android tilers in the field. Its workload is in the envelope
where the [paper][paper] finds tracking-free sync appropriate (_"when passes form chains"_).

- **Borrow:** global barriers with pass-kind-derived scope as the RHI default, plus an
  encoder-level opt-out for a future graph. A D `PassKinds` bitset costs nothing to keep.
  NGA's explicit `barrier(before, after)` can still be exposed under it.
- **Borrow:** usage-agnostic buffers with memory profiles, `GENERAL` everywhere (enable
  `VK_KHR_unified_image_layouts` when present), and one timeline semaphore per queue exposed as a
  counter value.
- **Borrow:** name- or field-keyed binding structs. D's compile-time reflection over a `struct`
  is a natural fit, and sparkles' `shader-compile` can emit the matching layout from the same D
  struct with no naga step.
- **Avoid:** per-bind descriptor-set allocation. Pair blade's sync model with NGA's data model
  (buffer device address plus one global descriptor heap/array), which bindless-capable Vulkan
  targets support.
- **Avoid:** `GENERAL` for MSAA colour targets until it is measured, and assuming that fewer
  barriers is always faster on tilers. Profile on Android before removing boundary barriers.
- **Avoid:** blade's docs drift. Keep the RHI's stated requirements generated from, or tested
  against, the code.

---

## Sources

- [kvark/blade at `3a7be75e`][tree] · [`docs/README.md`][readme] · [`blade-graphics/README.md`][gfx-readme] · [`docs/CHANGELOG.md`][changelog]
- [`blade-graphics/etc/motivation.md`][motivation] · [`FAQ.md`][faq] · [`performance.md`][perf]
- [`docs/synchronization.md`][sync-md] · [Malyshau, _Global Pass Barriers Without Per-Resource RHI Tracking: A Cross-Vendor Study with Blade_, arXiv 2607.26506, July 2026][paper] ([repository copy][paper-pdf])
- [`blade-graphics/src/lib.rs`][lib] · [`src/traits.rs`][traits] · [`src/shader.rs`][shader]
- [`src/vulkan/command.rs` — pass-kind barrier scopes][vk-scopes] · [`bind`][vk-bind] · [`init_texture`][vk-init-texture]
- [`src/vulkan/pipeline.rs` — inline uniform / UBO plain data][vk-plain] · [`src/vulkan/resource.rs` — buffer usage, BDA][vk-create-buffer] · [`src/vulkan/init.rs`][vk-init-ver]
- [`src/metal/command.rs` — argument tables][mtl-bind] · [`src/metal/mod.rs` — capabilities][mtl-caps] · [`src/metal/resource.rs`][mtl-resource] · [`src/gles/command.rs`][gles-barrier]
- [`examples/matmul/main.rs`][matmul] · [`matmul.wgsl`][matmul-wgsl] · [`blade-render/src/render/mod.rs`][render-mod]
- Related: [blade as a Vulkan wrapper][vk-blade] · [No Graphics API][nga] · [NGA implementation][nga-impl] · [wgpu][wgpu] · [NVRHI][nvrhi] · [Daxa][daxa] · [GPUI (Zed's renderer seam, now on wgpu)][gpui] · [naga][naga] · [Concepts][concepts] · [Comparison][comparison] · [Survey index][index]

<!-- References -->

[tree]: https://github.com/kvark/blade/tree/3a7be75e412b731d630f0a6ec0409472ccc06345
[readme]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/docs/README.md
[changelog]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/docs/CHANGELOG.md
[sync-md]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/docs/synchronization.md
[paper-pdf]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/docs/global-pass-barriers.pdf
[paper]: https://arxiv.org/abs/2607.26506
[gfx-readme]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/README.md
[motivation]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/etc/motivation.md
[motivation-states]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/etc/motivation.md#L35
[motivation-bind]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/etc/motivation.md#L37
[motivation-usage]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/etc/motivation.md#L68
[faq]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/etc/FAQ.md
[perf]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/etc/performance.md
[lib]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs
[lib-hal]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L62-L80
[lib-limits]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L86-L101
[lib-ctxdesc]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L130-L165
[lib-caps]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L353-L403
[lib-memory]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L476-L545
[lib-bufpiece]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L546-L599
[lib-resarray]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L601-L667
[lib-shaderbinding]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L1030-L1073
[lib-encdesc]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L1118-L1128
[lib-renderpipe]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L1539-L1549
[lib-rendertarget]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L1568-L1597
[lib-surface]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/lib.rs#L1598-L1633
[traits]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/traits.rs
[shader]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/shader.rs
[shader-fill]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/shader.rs#L570-L620
[vk-scopes]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/command.rs#L366-L530
[vk-barrier]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/command.rs#L544-L552
[vk-init-texture]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/command.rs#L763-L780
[vk-bind]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/command.rs#L1271-L1300
[vk-plain]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/pipeline.rs#L285-L312
[vk-nocache]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/pipeline.rs#L765
[vk-dynamic]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/pipeline.rs#L651-L658
[vk-create-buffer]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/resource.rs#L458-L496
[vk-mem-flags]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/resource.rs#L14-L52
[vk-init-ver]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/init.rs#L363-L366
[vk-unified]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/init.rs#L1371-L1374
[vk-devlost]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/vulkan/mod.rs#L890-L898
[mtl-bind]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/metal/command.rs#L97-L190
[mtl-caps]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/metal/mod.rs#L660-L700
[mtl-resource]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/metal/resource.rs#L190-L205
[gles-barrier]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-graphics/src/gles/command.rs#L1260
[macros]: https://github.com/kvark/blade/tree/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-macros
[matmul]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/examples/matmul/main.rs#L28-L174
[matmul-wgsl]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/examples/matmul/matmul.wgsl
[render-mod]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/blade-render/src/render/mod.rs#L560-L575
[snapshot]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/tests/snapshot.rs
[ci]: https://github.com/kvark/blade/blob/3a7be75e412b731d630f0a6ec0409472ccc06345/.github/workflows/check.yaml
[nga-hpp]: https://github.com/sebbbi/NoGraphicsAPI/blob/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89/include/NoGraphicsAPI/NoGraphicsAPI.hpp#L791
[nga]: ./no-graphics-api/index.md
[nga-impl]: ./no-graphics-api/implementation.md
[wgpu]: ./wgpu.md
[nvrhi]: ./nvrhi.md
[daxa]: ./daxa.md
[concepts]: ./concepts.md
[comparison]: ./comparison.md
[index]: ./index.md
[c-tiers]: ./concepts.md#abstraction-tiers
[c-bda]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ./concepts.md#image-layouts
[c-rg]: ./concepts.md#render-graphs
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-tbdr]: ./concepts.md#render-passes-and-tile-based-gpus
[c-xc]: ./concepts.md#shader-cross-compilation
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-devloss]: ./concepts.md#device-loss
[c-hw]: ./concepts.md#hardware-baseline
[vk-blade]: ../vulkan/rust-blade.md
[gpui]: ../ui-backend-seam/gpui.md
[naga]: ../shading-languages/naga.md
