# wgpu and `wgpu-hal` (Rust)

gfx-rs's GPU stack seen as an RHI with two tiers in one repository: `wgpu`, a safe, fully tracked implementation of WebGPU semantics (Firefox's WebGPU), and beneath it `wgpu-hal`, an unsafe, unvalidated, explicit-barrier portability layer over Vulkan, Metal, D3D12 and OpenGL ES that can be programmed directly.

| Field             | Value                                                                                                                                                                                                   |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | Rust (MSRV 1.87 for `wgpu`, `wgpu-core`, `wgpu-hal`, `naga`; 1.95 for the rest of the workspace — [README][readme-msrv])                                                                                |
| License           | MIT OR Apache-2.0 (dual)                                                                                                                                                                                |
| Repository        | [gfx-rs/wgpu][repo] · C bindings [gfx-rs/wgpu-native][wgpu-native]                                                                                                                                      |
| Documentation     | [docs.rs/wgpu][docs] · [docs.rs/wgpu-hal][hal-docs] · [wgpu.rs][site]                                                                                                                                   |
| Key authors       | gfx-rs community; Dzmitry Malyshau (kvark, original author), Connor Fitzgerald, Jim Blandy, Erich Gubler, Teodor Tanasoaia, Andreas Reich and many contributors; Mozilla (Firefox)                      |
| Category          | `tracked cross-API RHI` (`wgpu` + `wgpu-core`) over a `thin cross-API layer` (`wgpu-hal`) — see [abstraction tiers][c-tiers]                                                                            |
| Backends          | Vulkan (via `ash`; MoltenVK on Apple), Metal (via `objc2-metal`), D3D12 (via `windows`), OpenGL ES 3.0+ / GL 3.3+ / WebGL2 (secondary), browser WebGPU on Wasm, plus a no-op backend                    |
| Hardware floor    | Vulkan 1.0 instance (features above it are optional and reported as downlevel flags), D3D12 feature level 11_0, Metal-capable Apple GPUs, GLES 3.0 — see [Portability](#portability-and-hardware-floor) |
| Revision surveyed | `866211c609bb0c2021de2e0d6cbe76889eded92f` (2026-12-10), after release `v31.0.1` (2026-12-04)                                                                                                           |

> [!NOTE]
> wgpu as a **Vulkan wrapper** — its usage tracker, barrier derivation, fence
> model, lock architecture and the measured CPU cost of tracking — is covered
> in depth in [`../vulkan/rust-wgpu.md`][vk-wgpu]. Its capability model
> ("a request that fails, not a probe that degrades") is in
> [`../ui-backend-seam/wgpu.md`][seam-wgpu]; its shader translator in
> [naga][sl-naga]; the API it implements in [WebGPU][webgpu]. This page
> covers what is new from an RHI-design angle: the two-tier split, `wgpu-hal`'s
> contract, the native extensions beyond WebGPU, and 2025–2026 developments.

---

## Overview

### What it solves

`wgpu` gives Rust (and, through wgpu-native's `webgpu.h`, C and other languages) one safe API that runs on every desktop and mobile platform and in the browser. Its README: _"`wgpu` is a cross-platform, safe, pure-Rust graphics API. It runs natively on Vulkan, Metal, D3D12, and OpenGL; and on top of WebGL2 and WebGPU on wasm."_ ([README][readme]). The safe tier reimplements every WebGPU validation rule and derives every barrier, so it can back Firefox's WebGPU for untrusted pages.

Less often noticed is that the stack also contains a **second, independent RHI**. `wgpu-hal` is the layer `wgpu-core` drives, but it is a published crate with its own trait-based API, examples (`halmark`, `ray-traced-triangle`, `raw-gles`) and users. It keeps WebGPU's object model (bind groups, pipeline layouts, render passes) but removes validation and tracking and makes barriers, fences, mapping and command-buffer lifetimes the caller's job — the design point the [NGA][nga] blog and the [thin cross-API layers][c-tiers] ([NRI][nri], [blade][blade]) occupy.

### Design philosophy

The crate documentation of `wgpu-hal` states its contract ([`wgpu-hal/src/lib.rs` L1–L60][hal-lib-top]):

> _"`wgpu-hal` is a spiritual successor to gfx-hal, but with reduced scope, and oriented towards WebGPU implementation goals. It has no overhead for validation or tracking, and the API translation overhead is kept to the bare minimum by the design of WebGPU."_

> _"Our traits' contracts are *unsafe*: implementations perform minimal validation, if any, and incorrect use will often cause undefined behavior."_

and assigns all safety to the layer above ([L151–L186][hal-lib-validation]):

> _"The `wgpu` crate collection is intended for use in security-sensitive applications, like web browsers, where the API is available to untrusted code. … `wgpu-core`'s validation must be exhaustive, to ensure that even malicious content cannot provoke and exploit undefined behavior in the platform's graphics API."_

Any check that does appear in `wgpu-hal` for something `wgpu-core` should have enforced must report through `unreachable!`, "because problems detected at this stage always indicate a bug in `wgpu-core`" — validation lives in exactly one place. The candour extends to gaps: _"Unfortunately, `wgpu-hal`'s safety requirements are not fully documented."_ ([L63][hal-lib-top]).

The lineage matters. `gfx-hal` (2017–2021) was a Vulkan-shaped portability layer whose full generality (render-pass objects, descriptor pools, memory types) proved too costly to maintain across backends; `wgpu-hal` replaced it with "reduced scope": only what WebGPU needs, plus native extensions added one `Features` flag at a time.

---

## How it works

**Crates** (at `866211c`): `wgpu` (idiomatic Rust API; on Wasm can target browser WebGPU directly) → `wgpu-core` (validation, tracking, lifetime, IDs; also driven by Firefox and by `wgpu-native` over FFI) → `wgpu-hal` (backends) ; plus `wgpu-types` (shared descriptors, `Features`, `Limits`), `naga` (shader IR and translators), `wgpu-sync` (new in v31: the lock primitives, always `parking_lot` with `std`), `wgpu-core-remote` ("Remoting version of wgpu-core for browser implementing WebGPU"), `deno_webgpu`, `cts_runner`, `player` (trace replay).

**Sizes** (`find <dir> -name '*.rs' | xargs cat | wc -l`): `wgpu-hal/src` 60,331 lines (Vulkan backend 17,555; D3D12 11,131; GLES 11,967; Metal 10,532); the trait definitions alone, `wgpu-hal/src/lib.rs`, 3,372 lines; `wgpu-core/src` 54,683 (of which `track/` 3,715); `wgpu/src` 43,207; `naga/src` 126,658.

**The `wgpu-hal` traits** ([`lib.rs` L632–L2070][hal-api]): `Api` is a bundle of associated types (`Instance`, `Surface`, `Adapter`, `Device`, `Queue`, `CommandEncoder`, `CommandBuffer`, `Buffer`, `Texture`, `TextureView`, `Sampler`, `QuerySet`, `Fence`, `BindGroupLayout`, `BindGroup`, `PipelineLayout`, `ShaderModule`, `RenderPipeline`, `ComputePipeline`, `RayTracingPipeline`, `PipelineCache`, `AccelerationStructure`). The behavioural traits are `Instance`, `Surface`, `Adapter`, `Device` (resource and pipeline creation, `map_buffer`, fences, `wait`), `Queue` (`submit`, `present`), and `CommandEncoder` (passes, copies, draws, dispatches, ray tracing, `transition_buffers`/`transition_textures`). Dispatch is static — _"You must select a specific backend type like `vulkan::Api` or `metal::Api`"_ — with a `dynamic` module of `Dyn*` object-safe mirrors that `wgpu-core` uses to hold any backend at runtime.

A `wgpu-hal` frame, from the `halmark` example ([`wgpu-hal/examples/halmark/main.rs` L692–L790][halmark]) — the caller writes every texture transition and passes a fence value to `submit`:

```rust
// wgpu-hal/examples/halmark/main.rs (abridged)
let target_barrier0 = hal::TextureBarrier {
    texture: surface_tex.borrow(),
    range: wgpu_types::ImageSubresourceRange::default(),
    usage: hal::StateTransition {
        from: wgpu_types::TextureUses::UNINITIALIZED,
        to: wgpu_types::TextureUses::COLOR_TARGET,
    },
    queue_family_ownership_transfer: None,
};
unsafe {
    ctx.encoder.begin_encoding(Some("frame")).unwrap();
    ctx.encoder.transition_textures(iter::once(target_barrier0));
    ctx.encoder.begin_render_pass(&pass_desc).unwrap();
    ctx.encoder.set_render_pipeline(&self.pipeline);
    ctx.encoder.set_bind_group(&self.pipeline_layout, 0, &self.global_group, &[]);
}
for i in 0..self.bunnies.len() {
    let offset = (i as wgpu_types::DynamicOffset) * (self.local_alignment as wgpu_types::DynamicOffset);
    unsafe {
        ctx.encoder.set_bind_group(&self.pipeline_layout, 1, &self.local_group, &[offset]);
        ctx.encoder.draw(0, 4, 0, 1);
    }
}
unsafe {
    ctx.encoder.end_render_pass();
    ctx.encoder.transition_textures(iter::once(target_barrier1)); // COLOR_TARGET -> PRESENT
    let cmd_buf = ctx.encoder.end_encoding().unwrap();
    self.queue.submit(&[&cmd_buf], &[&surface_tex], (&mut ctx.fence, ctx.fence_value)).unwrap();
    self.queue.present(&self.surface, surface_tex, &[]).unwrap();
}
```

The same frame through `wgpu` has no barriers, no fence and no encoder reset; see the example in [`../vulkan/rust-wgpu.md`][vk-wgpu-how].

---

## Resources and memory

- **Objects, not pointers, at both tiers.** Buffers and textures are created with a usage set (`wgt::BufferUses`, `wgt::TextureUses`); there is no user-visible GPU address. `VK_KHR_buffer_device_address` is enabled and used **internally** — for ray-tracing shader binding tables and BLAS vertex input (`buffer_device_address` in [`vulkan/command.rs` L90–L130][hal-vk-bda]) — but no `Features` flag exposes [GPU pointers][c-bda] to shaders or to the application. A grep of `wgpu-types/src/features.rs` for `device_address`, `bindless` and `resource_table` finds nothing.
- **Suballocation is the backend's.** `wgpu-hal`'s `Device::create_buffer` takes `size`, `usage` and `MemoryFlags` (`TRANSIENT`, `PREFER_COHERENT`) and allocates internally; Vulkan and D3D12 use the `gpu-allocator` crate, with a separate pool for short-lived resources because _"gpu-allocator frees a block only after every allocation in it is freed"_ ([`vulkan/memory.rs` L1–L4][hal-vk-mem]). There is no heap, placement or aliasing API at either tier; `Device::generate_allocator_report` exposes the allocator's state.
- **Mapping differs by tier.** `wgpu` follows WebGPU (`map_async`, exclusive mapping, `MAP_WRITE` only with `COPY_SRC`) unless `MAPPABLE_PRIMARY_BUFFERS` (native-only, [`features.rs` L445][feat-mappable]) is requested. `wgpu-hal` maps **persistently**: _"the buffer can remain mapped on the CPU while the GPU reads or writes to it. You must explicitly indicate when data might need to be transferred"_ ([L43–L47][hal-lib-top]); `map_buffer` returns a `BufferMapping { ptr, is_coherent }` and the caller flushes/invalidates non-coherent ranges.
- **Upload paths** ([concepts][c-upload]): `Queue::write_buffer`/`write_texture` stage through an internal ring; `Queue::write_buffer_with` returns a mapped staging view to write into directly. ReBAR/UMA direct writes are reachable only via `MAPPABLE_PRIMARY_BUFFERS` or from `wgpu-hal`.
- **Imports**: `create_buffer_from_hal`/`create_texture_from_hal` and, new in v31, GLES DMA-BUF texture import and a hal `QueueFamilyOwnershipTransfer` on `TextureBarrier` for external-memory images ([`lib.rs` L2982–L3046][hal-barriers], [CHANGELOG][changelog-v31-hal]).

## Binding model

- **Base model: WebGPU's.** `BindGroupLayout` → `PipelineLayout` → immutable `BindGroup`, `set_bind_group(layout, index, group, dynamic_offsets)` — at the hal level too; `wgpu-hal` adds nothing like descriptor heaps. D3D12 maps bind groups onto CPU/GPU descriptor heaps with a range allocator ([`dx12/descriptor.rs`][hal-dx12-desc]); GLES flattens groups into linear texture/sampler/buffer slots and synthesizes combined texture-samplers per pipeline ([`gles/mod.rs`][hal-gles]).
- **Immediates** (formerly "push constants", renamed to match WebGPU's merged `immediate-data` proposal): `Features::IMMEDIATES`, `set_immediates(layout, offset_bytes, data)`, `var<immediate>` in WGSL ([`features.rs` L1545–L1575][feat-immediates]). Supported on DX12, Vulkan, Metal, emulated on GL.
- **"Bindless" = binding arrays (native-only).** `TEXTURE_BINDING_ARRAY`, `BUFFER_BINDING_ARRAY`, `STORAGE_RESOURCE_BINDING_ARRAY`, `UNIFORM_BUFFER_BINDING_ARRAYS`, `ACCELERATION_STRUCTURE_BINDING_ARRAY`, `PARTIALLY_BOUND_BINDING_ARRAY` and `SAMPLED_TEXTURE_AND_STORAGE_BUFFER_ARRAY_NON_UNIFORM_INDEXING` ([`features.rs` L469–L552][feat-binding-arrays]) give WGSL `binding_array<T, N>` entries in an ordinary bind group. v25 raised Metal's limit from 32–128 to 500,000 sampled textures and introduced `max_binding_array_elements_per_shader_stage`, with a new rule that a bind group holding a binding array may not contain uniform or dynamic-offset buffers — "This requirement comes from vulkan rules on `UpdateAfterBind` descriptors" ([CHANGELOG L2419–L2433][changelog-bindless]); Metal storage-buffer binding arrays arrived in v29 ([CHANGELOG L746][changelog-v29]).
- **What binding arrays are not**: they are **immutable** (the bind group is still created once; swapping one texture means a new bind group), and every element is **tracked** — `create_bind_group` inserts each view of a `TextureViewArray` into the group's usage set one by one ([`wgpu-core/src/device/resource.rs` L4008–L4026][core-bg-array]), so a 10,000-texture array costs 10,000 tracker entries per usage scope it joins. This is precisely the cost gpuweb's `GPUResourceTable` design ([WebGPU: bindless][webgpu-bindless]) avoids with per-slot usages; wgpu engineers co-wrote that proposal ("Bindless for WebGPU: wgpu edition", referenced from the [proposal][gpuweb-bindless]), but at `866211c` wgpu has **no resource-table implementation** (no `ResourceTable` symbol anywhere in the Rust sources).
- **How a draw gets its data**: bind groups + dynamic offsets + immediates + vertex/index buffers — the [binding model][c-binding] of WebGPU, with binding arrays as the only escape toward [bindless][c-bindless].

## Pipelines and shaders

- **PSOs** ([concepts][c-pso]) are WebGPU's: vertex layout, primitive, depth-stencil, multisample, fragment targets; v30 made vertex-buffer slots optional. Native additions: `POLYGON_MODE_LINE`/`POINT`, `CONSERVATIVE_RASTERIZATION`, `MULTIVIEW`, mesh pipelines (`VertexProcessor` is either a vertex stage or task+mesh stages, [`lib.rs` L2854][hal-api]) and ray-tracing pipelines.
- **Pipeline cache**: `Features::PIPELINE_CACHE` — Vulkan only; "Unimplemented Platforms: DX12, Metal" ([`features.rs` L915–L927][feat-pipeline-cache]).
- **Shaders through [naga][sl-naga]**: front ends WGSL, SPIR-V, GLSL; back ends SPIR-V, MSL, HLSL (then DXC or FXC), GLSL, WGSL ([`naga/src/front`, `naga/src/back`][naga-src]). naga validates the module and injects runtime checks — bounds checks, loop bounding, integer-division checks, workgroup-memory zeroing, ray-query and mesh-index clamps — selected per module by `ShaderRuntimeChecks`. `Device::create_shader_module_trusted` turns them off; on Metal the MSL writer also performs **vertex pulling** (`vertex_pulling_transform: true` in [`metal/device.rs` L276][hal-metal-vp]) — the Metal backend does not use hardware vertex fetch, whereas Vulkan binds real vertex buffers (`cmd_bind_vertex_buffers`) under robust buffer access.
- **Passthrough** (`PASSTHROUGH_SHADERS`, [`features.rs` L1086][feat-passthrough]): `create_shader_module_passthrough` hands backend-native code to the driver unparsed — `wgpu-hal`'s `ShaderInput` accepts `SpirV`, `Msl`, `MetalLib`, `Dxil`, `Hlsl` and `Glsl` alongside naga IR ([`lib.rs` L2735–L2755][hal-shader-input]). This is how mesh shaders run on Metal and D3D12 and how a non-WGSL toolchain (Slang, or sparkles' D→SPIR-V) can feed wgpu without naga.
- **Reflection**: pipelines with `layout: None` derive layouts from naga's reflection; there is no public reflection API beyond `get_bind_group_layout`.

## Synchronization

- **`wgpu` tier**: WebGPU usage scopes and derived barriers; one queue; `SubmissionIndex` + `Device::poll` for CPU waits. Detail in [`../vulkan/rust-wgpu.md` § Synchronization safety][vk-wgpu-sync]; the tracker costs are summarised under [Overhead](#overhead).
- **`wgpu-hal` tier**: **explicit, per-resource usage transitions.** _"You must record explicit barriers between different usages of a resource. For example, if a buffer is written to by a compute shader, and then used as and index buffer to a draw call, you must use `CommandEncoder::transition_buffers` between those two operations."_ ([L48–L52][hal-lib-top]). A barrier is `BufferBarrier { buffer, usage: StateTransition { from, to } }` or `TextureBarrier { texture, range, usage, queue_family_ownership_transfer }` ([L2962–L3046][hal-barriers]) — a **resource list** in [the vocabulary of this survey][c-barriers], expressed in WebGPU usage terms rather than stages and access masks; there is no global memory barrier and no split barrier.
- **Per backend**, the same call lowers very differently. Vulkan unions the stage masks of the whole batch and emits one legacy `vkCmdPipelineBarrier` with per-buffer `VkBufferMemoryBarrier`s ([`vulkan/command.rs` L316–L361][hal-vk-barrier]) — not synchronization2. D3D12 emits legacy transition and UAV barriers; a TODO notes "we should be using enhanced barriers" ([`dx12/command.rs` L1979][hal-dx12-barrier]). Metal's `transition_buffers` and `transition_textures` are **empty functions** ([`metal/command.rs` L595–L605][hal-metal-barrier]) — the backend relies on Metal's own hazard tracking for tracked resources.
- **Image layouts** ([concepts][c-layouts]) are implied by `TextureUses` (e.g. `COLOR_TARGET`, `PRESENT`, `UNINITIALIZED`); the caller names usages, the Vulkan backend picks layouts.
- **Fences**: `Api::Fence` is a monotonically increasing [timeline][c-timeline] — Vulkan timeline semaphore, or a pool of `VkFence`s when unavailable; `Queue::submit(command_buffers, surface_textures, (fence, value))` signals it and `Device::wait` blocks on it ([`lib.rs` L1296–L1420][hal-queue]). Submissions on one queue execute in order with full visibility ("All results produced by one submission are visible to the next").
- **Queues**: one per device. v31 lets `Adapter::open` choose which queue family ([changelog fragment][changelog-qf]) and lists families in `AdapterInfo::queue_families`, but there is still no second queue and therefore no async compute or transfer queue at either tier.
- **Render graph**: none at either tier.

## Commands and submission

- **Encoder lifecycle** (hal): `begin_encoding` → record → `end_encoding` returns a `CommandBuffer` that must not outlive its encoder; `reset_all` reclaims every buffer the encoder produced ([`lib.rs` L1477–L1540][hal-encoder]). An encoder is a reusable pool-like object, not a [transient command buffer][c-transient] API; `wgpu` hides this behind single-use `CommandEncoder`s.
- **Passes**: render, compute and ray-tracing passes; `begin_render_pass` "clear[s] all active bindings". Load/store ops per attachment; `TRANSIENT` texture usage maps to memoryless/lazily allocated attachments where supported.
- **Indirect and GPU-driven**: `draw_indirect`, `draw_indexed_indirect`, `*_indirect_count` (`MULTI_DRAW_INDIRECT_COUNT`, [`features.rs` L590][feat-mdi]), `dispatch_workgroups_indirect`, `draw_mesh_tasks(_indirect(_count))`, `trace_rays_indirect`. `wgpu-core` validates indirect arguments on the GPU (`indirect_validation/`). On Metal, fixed-count multi-draws of at least 512 draws are lowered to **indirect command buffers** filled by a compute pre-pass, a threshold measured on A10X–M4 Max ("The CPU crossover sits between 256 and 1024 draws depending on the device", [`metal/icb.rs` L25–L34][hal-metal-icb]); `encode_deferred_multi_draws` was added to the hal trait for this.
- **Multithreading**: `wgpu` types are `Send + Sync`; encoders record on any thread and `Queue::submit` serializes. Contention characteristics are in [`../vulkan/rust-wgpu.md`][vk-wgpu-overhead]. Hal encoders are `&mut self` and externally synchronized.
- **Bundles**: `RenderBundle` (WebGPU semantics) for pre-validated draw lists.

## Presentation and device lifecycle

- **Surfaces** from `raw-window-handle` (Wayland, X11/XCB, Win32, `CAMetalLayer`, Android, web canvas). v31 added a DXGI swapchain path for Vulkan on Windows and hal hooks to attach `pNext` chains to present, swapchain-create and submit infos (`set_next_present_chain`, `set_next_swapchain_create_chain`, `set_next_submit_chain`) — enough to drive `VK_NV_low_latency2` (Reflex) and `VK_NV_present_metering` from outside wgpu ([CHANGELOG][changelog-v31-hal]). `Queue::present` takes damage rectangles.
- **Device loss** ([concepts][c-devloss]): `DeviceLostReason::{Unknown, Destroyed}` via a device-lost callback; recovery means a new device ([`wgpu-types/src/lib.rs` L678–L683][wgt-lost]). Hal reports `DeviceError::Lost` and nothing more.
- **Headless**: adapters without surfaces; the `noop` backend runs the whole stack without a GPU (useful for API tests).

## Portability and hardware floor

- **Supported platforms** (README table): Vulkan first-class on Windows/Linux/Android, MoltenVK on Apple; Metal first-class on Apple; DX12 first-class on Windows; OpenGL "downlevel/best effort" (GL 3.3+, GLES 3.0+, WebGL2, ANGLE); browser WebGPU on Wasm ([README][readme-platforms]).
- **Floors**: the Vulkan backend accepts a Vulkan 1.0 instance and enables 1.1–1.3 features (timeline semaphores, descriptor indexing, image robustness, multiview) when present ([`vulkan/adapter.rs` L136–L170][hal-vk-adapter]); D3D12 creates devices at feature level 11_0 and probes up to 12_2 ([`dx12/adapter.rs` L185–L205][hal-dx12-adapter]). Below WebGPU's requirements an adapter is still exposed, with `DownlevelCapabilities` listing what it lacks — wgpu predates and parallels WebGPU's compatibility mode.
- **Capability querying**: `Features` (WebGPU-standard bits plus native bits, split into `FeaturesWebGPU`/`FeaturesWGPU`), `Limits`, `DownlevelFlags`. `EXPERIMENTAL_*` features additionally require an `ExperimentalFeatures` token whose docs say they "may result in undefined behavior when used incorrectly" ([`wgpu-types/src/tokens.rs`][wgt-tokens]).
- **Native extensions in 2025–2026** (all native-only, [`features.rs`][feat]):

| Capability                      | Flag(s)                                                                     | Status at `866211c`                                                                                  |
| ------------------------------- | --------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| Mesh and task shaders           | `EXPERIMENTAL_MESH_SHADER` (+ `_MULTIVIEW`, `_POINTS`)                      | v28 (2025-12-17): full on Vulkan incl. WGSL; Metal and DX12 via passthrough, HLSL writer later added |
| Ray queries                     | `EXPERIMENTAL_RAY_QUERY`, `EXPERIMENTAL_RAY_HIT_VERTEX_RETURN`              | Experimental; BLAS/TLAS API in `wgpu`                                                                |
| Ray-tracing pipelines           | `EXPERIMENTAL_RAY_TRACING_PIPELINES` (+ `_INDIRECT`, `_INVOCATION_REORDER`) | Experimental; hal `RayTracingPipeline`, `trace_rays`                                                 |
| Cooperative matrices            | `EXPERIMENTAL_COOPERATIVE_MATRIX`                                           | Experimental                                                                                         |
| Binding arrays (bindless-lite)  | `*_BINDING_ARRAY`, non-uniform indexing, partially bound                    | Stable native; limits up to 500k (Metal) / 1M                                                        |
| Immediates                      | `IMMEDIATES`                                                                | Shared with WebGPU (merged proposal)                                                                 |
| Multi-draw indirect count       | `MULTI_DRAW_INDIRECT_COUNT`                                                 | Stable native; Metal ICB lowering                                                                    |
| 64-bit ints/atomics, f64, i16   | `SHADER_INT64`, `SHADER_INT64_ATOMIC_*`, `SHADER_F64`, `SHADER_I16`         | Stable native                                                                                        |
| Passthrough shaders             | `PASSTHROUGH_SHADERS`                                                       | Vulkan, DX12, Metal, WebGPU                                                                          |
| GPU pointers / descriptor heaps | —                                                                           | **Absent**; BDA used internally for ray tracing only                                                 |

- **Tile-based GPUs**: `TRANSIENT` attachments (memoryless on Apple, re-added for A7 in v28.0.1); no subpasses or framebuffer fetch.
- **Software rasterizers**: lavapipe and llvmpipe are in CI; the mesh-shader feature notes "Some Mesa drivers including LLVMPIPE but not RADV fail to run the naga generated code" ([`features.rs` L1000–L1028][feat-mesh]); WARP on D3D12.

## Tooling and validation

- **`wgpu`**: WebGPU error model (error scopes, uncaptured-error handler that panics by default on native), labels on every object, debug markers forwarded to RenderDoc/PIX/Xcode; `Device::start_graphics_debugger_capture` (hal `start_graphics_debugger_capture`) triggers RenderDoc or Xcode capture programmatically. API **trace and replay** (`player`) exists only at the `wgpu-core` level.
- **`wgpu-hal`**: no validation by design; the backend's own debug layers (Vulkan validation, D3D12 debug layer with message capture, Metal API validation) are the only net. Hal-level "defense in depth" checks use `unreachable!`.
- **CTS**: `cts_runner` runs the WebGPU CTS through `deno_webgpu`.

## Overhead

- The measured cost of the tracked tier over raw `wgpu-hal` — 5–10 % in a real app, ~2× CPU worst case comparing `halmark` with `bunnymark` — and the lock-contention history are documented in [`../vulkan/rust-wgpu.md` § Overhead & escape hatches][vk-wgpu-overhead]. Not repeated here.
- **Hal-level costs** worth noting for an RHI design: `wgpu-hal` keeps WebGPU's object granularity (bind groups, texture views, pipeline layouts), so it inherits WebGPU's per-object CPU work even without validation; barriers are per-resource lists that the Vulkan backend coalesces into one `vkCmdPipelineBarrier` per call; the hal API takes iterators and lets backends allocate temporaries in per-encoder scratch vectors.
- **Shader-side costs**: naga's bounds checks, loop bounding and zero-initialisation run on the GPU unless `create_shader_module_trusted` disables them; the mesh-shader docs warn that zero-initialising workgroup memory "can be expensive due to zero initialization being single-threaded currently" ([`features.rs` L1000–L1028][feat-mesh]).
- **Bindless cost** grows with array size because elements are individually tracked (see [Binding model](#binding-model)).

## API surface and ergonomics

- **Rust-first.** `wgpu` is idiomatic Rust (`Arc`-backed handles, descriptors with lifetimes, `Result`-less creation with deferred errors); `wgpu-hal` is a set of `unsafe` traits with associated types and generic iterator parameters — **not** bindable from D directly (no C ABI, monomorphized generics).
- **C ABI through wgpu-native**: [gfx-rs/wgpu-native][wgpu-native] at `418b61e` (2026-12-03) wraps `wgpu-core` **29.0.1** (two majors behind trunk's 31) behind `webgpu.h` (submodule pinned to `webgpu-headers` `673658b`) plus `ffi/wgpu.h` (1,601 lines) for native extensions: `WGPUNativeFeature_Immediates`, `_TextureBindingArray`, `_MultiDrawIndirectCount`, `_PipelineStatisticsQuery` and others ([`ffi/wgpu.h`][wgpu-native-h]). `webgpu-headers` warns that wgpu-native "does not yet implement the stable version of this header" ([WebGPU page][webgpu-api]).
- **From D**: [`bindbc-wgpu`][bindbc] (`~/code/repos/bindbc-wgpu`, `1edd4f5`, BSL-1.0) dynamically loads `libwgpu_native` through `bindbc-loader` and translates both headers to D (`c/webgpu.d` 1,537 lines, `c/wgpu.d` 350 lines, `c/proc.d` 302 lines of function-pointer types); its loader binds every `wgpu*` symbol by reflection (`static foreach (symbol; __traits(allMembers, bindbc.wgpu.funcs))`) and reports `WGPUSupport.wgpu25` ([`loader.d` L101–L128][bindbc-loader]) — it targets wgpu-native v25-era headers and would need regeneration for current wgpu-native. Only `wgpu`'s safe tier is reachable this way; `wgpu-hal`'s explicit-barrier tier has no C ABI.
- **Churn**: majors every ~3 months (v28 2025-12-17, v29 2026-03-18, v30 2026-07-01, v31 2026-12-04, per [CHANGELOG][changelog]), each with breaking changes; hal is documented as less stable still.

---

## Strengths

- **Two tiers, one codebase**: a safe tracked API for most users and an unsafe explicit API for engines, sharing backends, shader translation and resource types; validation exists in exactly one layer and the hal states that rule in writing.
- **The broadest backend coverage in the Rust ecosystem**, battle-tested by Firefox, Bevy, Deno and Servo, including GLES 3.0 and WebGL2 floors and browser WebGPU.
- **Aggressive native extension track**: mesh shaders, ray queries and pipelines, cooperative matrices, binding arrays, 64-bit atomics, multi-draw-indirect-count, passthrough shaders in SPIR-V/MSL/DXIL/HLSL/GLSL — all behind explicit feature flags with an experimental-features token.
- **Measured, documented backend engineering** (Metal ICB crossover measured on five devices; known driver bugs recorded next to features).
- **`wgpu-hal`'s persistent mapping and fence-value timeline** are the right primitives for an explicit layer.
- **Escape hatches everywhere**: `as_hal`, `*_from_hal`, raw handles, `pNext` chain hooks, device-from-raw on D3D12.

## Weaknesses

- **Neither tier is modern-bindless**: no GPU pointers, no descriptor heaps, no resource tables; binding arrays are immutable and per-element tracked. NGA-style APIs are not expressible.
- **`wgpu-hal` is "thin" only relative to `wgpu`**: it keeps WebGPU's object model (bind groups, layouts, views), uses legacy barrier APIs on Vulkan and D3D12, and its safety contract is admittedly incompletely documented.
- **Single queue** at both tiers; no async compute or copy.
- **Barrier lists are resource lists** (`from`/`to` usage per resource), not global stage barriers — the opposite of the NGA and modern-hardware argument.
- **Pipeline cache Vulkan-only**; many native features Vulkan-only or passthrough-only.
- **C access lags**: wgpu-native trails trunk by two majors and the stable `webgpu.h`; `wgpu-hal` is Rust-only.
- **Release churn** of quarterly breaking majors.

## Key design decisions and trade-offs

| Decision                                                             | Rationale                                                                             | Trade-off                                                                                         |
| -------------------------------------------------------------------- | ------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| Split safe tracked tier (`wgpu-core`) from unsafe hal                | Validate once, in backend-independent code; hal stays minimal and reusable            | Two APIs to document and keep stable; hal misuse is UB; hal docs incomplete                       |
| Hal keeps WebGPU's object model                                      | Minimal translation from `wgpu-core`; one design for all backends                     | Hal inherits bind groups, views and layouts — not a path to pointer/heap designs                  |
| Hal barriers as per-resource usage transitions                       | Matches what `wgpu-core`'s tracker produces; maps to Vulkan/D3D12 legacy barriers     | No global barriers, no split barriers; Metal ignores them; more CPU work than stage-only barriers |
| Static dispatch over an `Api` trait, plus `Dyn*` mirrors             | Monomorphized backend code; runtime backend choice in `wgpu-core`                     | Rust-only surface; large generic code; no C ABI for hal                                           |
| Persistent mapping in hal, exclusive mapping in `wgpu`               | Hal exposes what hardware does; `wgpu` must satisfy WebGPU                            | Users at the safe tier pay extra copies unless they opt into a native-only feature                |
| Native features behind flags, experimental ones behind a token       | Ship mesh shaders, ray tracing, coop-matrix early without breaking WebGPU portability | Fragmented support matrix; experimental features may be UB                                        |
| Bindless as binding arrays inside bind groups                        | Fits the existing tracker and Vulkan descriptor indexing                              | Immutable, per-element tracking cost; `UpdateAfterBind` restrictions leak into validation rules   |
| naga translation with injected runtime checks; passthrough as escape | One safe shader path for all backends; native code when needed                        | GPU cost of checks; passthrough loses validation and portability                                  |

## Relevance to sparkles

- **The two-tier split is the main lesson.** A D RHI can mirror it: an explicit, unvalidated core (where `libs/vulkan` already lives) and an optional checked layer above, with the rule — stated as bluntly as `wgpu-hal` does — that validation lives in one layer and lower-layer checks are bug assertions. D's `debug { }` blocks and `-checkaction` fit the "defense in depth reports a bug" stance.
- **Do not copy `wgpu-hal`'s object model.** It is thin relative to `wgpu`, not relative to Vulkan 1.3 or NGA: bind groups, per-resource usage barriers and legacy barrier calls are exactly what a modern-hardware RHI ([NGA][nga], [NRI][nri]) removes. Borrow its fence-value timeline, persistent mapping and `Dyn*`-over-static-dispatch pattern instead.
- **Passthrough SPIR-V** means sparkles' D→SPIR-V shaders could run on wgpu's Vulkan backend unchanged, and on Metal/D3D12 via naga's SPIR-V front end (subject to naga accepting ldc2-vulkan output — unverified).
- **`bindbc-wgpu` proves the C route works from D** but targets a stale header; if sparkles ever wants a WebGPU/Wasm backend, generating bindings from `webgpu.yml` ([WebGPU page][webgpu-api]) is preferable to maintaining hand translations.
- **Metal lessons transfer**: on Apple, barriers can be no-ops under Metal hazard tracking, and ICB lowering pays off only past a measured draw-count threshold — data points for sparkles' MoltenVK-versus-native-Metal decision. See [comparison][comparison] and [sparkles baseline][baseline].

## Sources

- [gfx-rs/wgpu repository][repo] · [README][readme] · [CHANGELOG][changelog]
- [`wgpu-hal/src/lib.rs` — crate docs, traits, barriers, queue][hal-lib-top]
- [`wgpu-hal/examples/halmark/main.rs`][halmark]
- [`wgpu-hal/src/vulkan/command.rs`][hal-vk-barrier] · [`vulkan/memory.rs`][hal-vk-mem] · [`vulkan/adapter.rs`][hal-vk-adapter]
- [`wgpu-hal/src/metal/command.rs`][hal-metal-barrier] · [`metal/icb.rs`][hal-metal-icb] · [`metal/device.rs`][hal-metal-vp]
- [`wgpu-hal/src/dx12/command.rs`][hal-dx12-barrier] · [`dx12/descriptor.rs`][hal-dx12-desc] · [`dx12/adapter.rs`][hal-dx12-adapter] · [`gles/mod.rs`][hal-gles]
- [`wgpu-types/src/features.rs`][feat] · [`wgpu-types/src/tokens.rs`][wgt-tokens] · [`wgpu-types/src/lib.rs`][wgt-lost]
- [`wgpu-core/src/device/resource.rs`][core-bg-array]
- [`naga/src`][naga-src]
- [gfx-rs/wgpu-native][wgpu-native] · [`ffi/wgpu.h`][wgpu-native-h]
- [DLangGamedev/bindbc-wgpu][bindbc] · [`src/bindbc/wgpu/loader.d`][bindbc-loader]
- [gpuweb bindless proposal][gpuweb-bindless]
- [docs.rs/wgpu][docs] · [docs.rs/wgpu-hal][hal-docs] · [wgpu.rs][site]
- Related: [WebGPU][webgpu] · [`../vulkan/rust-wgpu.md`][vk-wgpu] · [`../ui-backend-seam/wgpu.md`][seam-wgpu] · [naga][sl-naga] · [blade][blade] · [NRI][nri] · [No Graphics API][nga] · [concepts][concepts] · [index][index]

<!-- References -->

[repo]: https://github.com/gfx-rs/wgpu/tree/866211c609bb0c2021de2e0d6cbe76889eded92f
[readme]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/README.md
[readme-msrv]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/README.md#L98-L113
[readme-platforms]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/README.md#L66-L80
[changelog]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/CHANGELOG.md
[changelog-v31-hal]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/CHANGELOG.md#L249-L260
[changelog-bindless]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/CHANGELOG.md#L2419-L2433
[changelog-v29]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/CHANGELOG.md#L740-L750
[changelog-qf]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/changelog.d/hal-open-queue-family.md
[docs]: https://docs.rs/wgpu/latest/wgpu/
[hal-docs]: https://docs.rs/wgpu-hal/latest/wgpu_hal/
[site]: https://wgpu.rs/
[hal-lib-top]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L1-L70
[hal-lib-validation]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L151-L186
[hal-api]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L632-L692
[hal-queue]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L1296-L1420
[hal-encoder]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L1477-L1548
[hal-barriers]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L2960-L3046
[hal-shader-input]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/lib.rs#L2735-L2755
[halmark]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/examples/halmark/main.rs#L692-L790
[hal-vk-bda]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/vulkan/command.rs#L90-L130
[hal-vk-barrier]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/vulkan/command.rs#L316-L361
[hal-vk-mem]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/vulkan/memory.rs#L1-L4
[hal-vk-adapter]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/vulkan/adapter.rs#L136-L171
[hal-metal-barrier]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/metal/command.rs#L595-L605
[hal-metal-icb]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/metal/icb.rs#L1-L34
[hal-metal-vp]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/metal/device.rs#L270-L279
[hal-dx12-barrier]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/dx12/command.rs#L1979
[hal-dx12-desc]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/dx12/descriptor.rs
[hal-dx12-adapter]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/dx12/adapter.rs#L180-L206
[hal-gles]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-hal/src/gles/mod.rs
[feat]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs
[feat-mappable]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L430-L445
[feat-binding-arrays]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L455-L552
[feat-mdi]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L575-L590
[feat-pipeline-cache]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L915-L927
[feat-mesh]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L1000-L1028
[feat-passthrough]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L1069-L1086
[feat-immediates]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/features.rs#L1545-L1575
[wgt-tokens]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/tokens.rs
[wgt-lost]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-types/src/lib.rs#L678-L683
[core-bg-array]: https://github.com/gfx-rs/wgpu/blob/866211c609bb0c2021de2e0d6cbe76889eded92f/wgpu-core/src/device/resource.rs#L4008-L4026
[naga-src]: https://github.com/gfx-rs/wgpu/tree/866211c609bb0c2021de2e0d6cbe76889eded92f/naga/src
[wgpu-native]: https://github.com/gfx-rs/wgpu-native/tree/418b61e84a87cfb3230f11f89ec7230b43dd6f8d
[wgpu-native-h]: https://github.com/gfx-rs/wgpu-native/blob/418b61e84a87cfb3230f11f89ec7230b43dd6f8d/ffi/wgpu.h
[bindbc]: https://github.com/DLangGamedev/bindbc-wgpu/tree/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44
[bindbc-loader]: https://github.com/DLangGamedev/bindbc-wgpu/blob/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44/src/bindbc/wgpu/loader.d#L101-L128
[gpuweb-bindless]: https://github.com/gpuweb/gpuweb/blob/e868a14cc11c83fed872cbae9fefbe1b0a13560a/proposals/bindless.md
[webgpu]: ./webgpu.md
[webgpu-bindless]: ./webgpu.md#bindless-the-2026-status
[webgpu-api]: ./webgpu.md#api-surface-and-ergonomics
[nga]: ./no-graphics-api/index.md
[nri]: ./nri.md
[blade]: ./blade.md
[comparison]: ./comparison.md
[baseline]: ./sparkles-baseline.md
[index]: ./index.md
[concepts]: ./concepts.md
[c-tiers]: ./concepts.md#abstraction-tiers
[c-bda]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ./concepts.md#image-layouts
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-devloss]: ./concepts.md#device-loss
[vk-wgpu]: ../vulkan/rust-wgpu.md
[vk-wgpu-how]: ../vulkan/rust-wgpu.md#how-it-works
[vk-wgpu-sync]: ../vulkan/rust-wgpu.md#synchronization-safety
[vk-wgpu-overhead]: ../vulkan/rust-wgpu.md#overhead--escape-hatches
[seam-wgpu]: ../ui-backend-seam/wgpu.md
[sl-naga]: ../shading-languages/naga.md
