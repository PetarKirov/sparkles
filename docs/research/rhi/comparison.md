# Comparison: Render Hardware Interfaces and the No Graphics API Thesis

The capstone of the RHI survey. It contains an at-a-glance table and one comparison per
dimension of the shared analysis spine. It then states the consensus the field has reached,
the trade-offs still open, and a verdict on each claim of
[No Graphics API][nga] against the evidence the deep-dives collected. It ends with a
**delta table** from today's sparkles stack ([sparkles-baseline][baseline]) to the field,
and the design options it leaves.

> [!NOTE]
> Every row summarizes a deep-dive, and the deep-dive is the source of truth: follow the
> link for the citation. Where this page draws its own conclusion, the paragraph says so.
> Numbers carry the revision and date given in the deep-dive's metadata table.

**Last reviewed:** December 11, 2026

---

## At a glance

| System                      | Tier                        | Backends                                       | Memory                                   | Binding                                          | Sync exposed to the application                       | Floor                                        | C ABI                  | Link                          |
| --------------------------- | --------------------------- | ---------------------------------------------- | ---------------------------------------- | ------------------------------------------------ | ----------------------------------------------------- | -------------------------------------------- | ---------------------- | ----------------------------- |
| **No Graphics API** (blog)  | native-API proposal         | none (paper)                                   | `gpuMalloc` CPU-mapped, pointers         | one root pointer + 32-bit texture-heap index     | global stage barriers + GPU-memory split barriers     | Turing / RDNA2 / M1 / Mali-G710 (claimed)    | C-style sketch         | [no-graphics-api][nga]        |
| **NoGraphicsAPI**           | thin cross-API              | Vulkan 1.4 + heap + mesh; Metal 4              | app-partitioned heaps, typed pointers    | root pointer; app-owned texture/sampler heaps    | global `VkMemoryBarrier2`; images in `GENERAL`        | descriptor-heap drivers (≈12.5 % of reports) | C++ (shim needed)      | [implementation][nga-impl]    |
| **NRI**                     | thin cross-API              | D3D11/12, Vulkan, Metal 4, WebGPU (exp.)       | Vulkan- or D3D12-style; VMA/D3D12MA opt. | sets/pools → `NRIDescriptorHeap` (v191)          | resource lists + global (Enhanced-Barrier shape)      | Vulkan 1.2 + sync2; D3D11 FL 11              | yes (tables)           | [nri][nri]                    |
| **The Forge**               | thin cross-API              | D3D12, Vulkan, Metal, consoles (one per build) | engine allocator                         | unified root signature, 4 frequency tables       | resource lists (lowered to global on Vulkan)          | per platform                                 | C99, varies by backend | [the-forge][forge]            |
| **`wgpu-hal`**              | thin cross-API              | Vulkan, Metal, D3D12, GLES                     | buffer objects                           | bind groups, pipeline layouts                    | per-resource `StateTransition` lists                  | Vulkan 1.0 + downlevel flags                 | no (Rust)              | [wgpu][wgpu]                  |
| **blade**                   | thin cross-API              | Vulkan, Metal, GLES                            | buffer objects, persistent map           | named `ShaderData` structs (reflection)          | one inferred global barrier per pass                  | Vulkan 1.1 + timeline                        | no (Rust)              | [blade][blade]                |
| **Daxa**                    | bindless-first Vulkan       | Vulkan 1.3                                     | VMA buffers, BDA everywhere              | global id-indexed set + ≤128 B push constant     | stage+access global barriers; `TaskGraph`             | Turing / RDNA3 / Arc                         | yes                    | [daxa][daxa]                  |
| **NVRHI**                   | tracked cross-API           | D3D12, Vulkan 1.3 (D3D11 removed 2026-11-12)   | per-resource allocations                 | binding layouts/sets; untracked bindless tables  | automatic per resource; opt-out                       | Vulkan 1.3                                   | no (C++)               | [nvrhi][nvrhi]                |
| **`wgpu`**                  | tracked cross-API           | as `wgpu-hal`, plus browsers                   | buffer objects                           | bind groups; `binding_array` (native)            | none: usage scopes, automatic                         | WebGPU core / downlevel                      | via `webgpu.h`         | [wgpu][wgpu]                  |
| **WebGPU**                  | native API (portable)       | D3D12, Metal, Vulkan; compat: D3D11, GLES 3.1  | buffer objects, `mapAsync`               | bind groups (bindless is a draft)                | none: usage scopes                                    | WebGPU core / compat                         | `webgpu.h`             | [webgpu][webgpu]              |
| **Diligent**                | tracked cross-API           | D3D11/12, Vulkan, GL, WebGPU, Metal (closed)   | buffer objects                           | resource signatures, SRB, by update frequency    | per-call: automatic, verify or manual lists           | D3D11 / GL-era                               | yes (vtables)          | [diligent][diligent]          |
| **SDL_GPU**                 | tracked cross-API           | Vulkan, D3D12, Metal (+WebGPU in tree)         | buffer objects; transfer buffers only    | fixed slots per stage                            | none: `cycle` flag, pass boundaries                   | Vulkan 1.0, "99 % support" rule              | yes                    | [sdl-gpu][sdl]                |
| **LLGL**                    | tracked cross-API           | D3D11/12, Vulkan, GL/GLES/WebGL, Metal         | buffer objects                           | pipeline layouts + resource heaps                | automatic "home layouts"; coarse flags                | GL / D3D11-era                               | yes (generated)        | [llgl][llgl]                  |
| **sokol_gfx**               | immediate / legacy          | GL, GLES3, D3D11, Metal, WebGPU, Vulkan (exp.) | pooled objects, no mapping               | `sg_bindings`, `views[32]`                       | none                                                  | GLES3 / WebGL2                               | yes (header)           | [sokol-gfx][sokol]            |
| **bgfx**                    | immediate / legacy          | 8+ incl. consoles                              | handles, transient buffers               | named uniforms, 16 samplers                      | none; sort keys order a frame                         | GLES3 / WebGL2 / Vulkan 1.1                  | yes (C99)              | [bgfx][bgfx]                  |
| **Unreal RHI**              | engine                      | D3D12/11, Vulkan, Metal, GLES, consoles        | engine pools; RDG transient aliasing     | shader parameter structs; bindless opt-in        | RDG derives barriers                                  | `ES3_1` / `SM5` / `SM6`                      | no                     | [unreal-rhi][unreal]          |
| **Godot `RenderingDevice`** | engine                      | Vulkan, D3D12, Metal                           | VMA / D3D12MA                            | uniform sets (no bindless)                       | automatic: graph levels, one merged barrier each      | Vulkan 1.0, D3D12 FL 11                      | no                     | [godot][godot]                |
| **Filament backend**        | engine                      | GL/GLES, Vulkan, Metal, WebGPU                 | handle allocator, driver thread          | ≤4 descriptor sets                               | none; `FrameGraph` orders passes                      | GLES 3.0                                     | no                     | [filament][filament]          |
| **Wicked `wiGraphics`**     | engine                      | D3D12, Vulkan, Metal 4                         | buffer objects                           | bindless by default; indices in push constants   | resource lists (lowered to global on Vulkan, Metal 4) | D3D12 / Vulkan desktop; Metal 4              | no                     | [wicked-engine][wicked]       |
| **sparkles today**          | not an RHI (single backend) | Vulkan (MoltenVK on macOS)                     | frame arena, staging                     | per-frame descriptor sets, 3 images + 2 samplers | per-image sync1 barriers                              | Vulkan 1.1 (Adreno 660 reference)            | D, over ImportC        | [sparkles-baseline][baseline] |

---

## Resources and memory

Three models coexist:

1. **Buffer objects plus an allocator**: the 2016 model of Vulkan and D3D12. The
   application or the RHI creates a `VkBuffer` and binds memory; VMA or D3D12MA
   suballocate. This is the model of [NRI][nri], [NVRHI][nvrhi] (one allocation per
   resource unless `isVirtual`), [Godot][godot], [Diligent][diligent], [The Forge][forge],
   [`wgpu-hal`][wgpu] and [SDL_GPU][sdl].
2. **Buffer objects with every usage flag and a device address**. A buffer is created
   only with size and memory type, so it is in effect "memory with a pointer". This is
   the model of [Daxa][daxa] (`daxa_BufferInfo` = `{size, memory_flags, name}`) and
   [blade][blade] (`{name, size, memory}`).
3. **Raw heaps partitioned by the application**: [NoGraphicsAPI][nga-impl]
   (`create_gpu_heap`, bump and heap allocators in the utility library) and the blog's
   `gpuMalloc`. No public buffer object exists.

The second model already delivers most of the third's ergonomics on Vulkan 1.2. The
step from model 2 to model 3 removes the last object, and with
`VK_KHR_device_address_commands` (2026-03-13) the last buffer-object parameters of
commands too ([native-apis][native]).

**Uploads.** Persistent CPU mapping of device-local memory (ReBAR / UMA) is the default
upload path in NoGraphicsAPI, Daxa and blade. NRI exposes it as `DEVICE_UPLOAD`, D3D12 as
GPU upload heaps (2024-03-11). The portable layers refuse it: WebGPU maps exclusively
(`mapAsync`), SDL_GPU maps only transfer buffers, and sokol_gfx does not map at all. They
pay a copy pass even on UMA hardware. Textures stay on the staging path everywhere,
because their layouts are opaque (see
[concepts § upload paths][c-upload]). Sparkles uploads through staging only, from a frame
arena ([baseline][baseline]).

## Binding model

The field is converging on **one global descriptor heap indexed by small integers**,
reached from different starting points:

| Route to the heap                       | Systems                                                                                                         |
| --------------------------------------- | --------------------------------------------------------------------------------------------------------------- |
| Native heap from the start              | D3D12 SM 6.6 `ResourceDescriptorHeap` (2021)                                                                    |
| Global update-after-bind descriptor set | [Daxa][daxa] (fixed-capacity "mega set"), [Wicked][wicked] (6–7 per-type sets on Vulkan)                        |
| Retrofitted extension                   | [NRI][nri] `NRIDescriptorHeap` (v191, SM 6.6 + `VK_EXT_descriptor_heap`), Unreal (per-platform bindless levels) |
| Application-owned heap as plain memory  | [NoGraphicsAPI][nga-impl] (opaque heap, CPU writes), Wicked on Metal 4 (`IRDescriptorTableEntry` buffers)       |
| Proposal only                           | [WebGPU][webgpu] `GPUResourceTable` (draft, ≤ 65,536 entries)                                                   |
| Declined on principle                   | [SDL_GPU][sdl] ("one way to do things"), [sokol_gfx][sokol], [bgfx][bgfx], [Filament][filament], [Godot][godot] |

What a draw passes to find its data differs more:

- **A root pointer** to application memory: NoGraphicsAPI, which pushes an 8-byte address
  through `vkCmdPushDataEXT`.
- **Push-constant indices**: Daxa (≤ 128 bytes, with 33 pre-created pipeline layouts),
  Wicked (22 dwords on Vulkan, 12 root constants on D3D12).
- **Retained sets or groups**: NVRHI, NRI, wgpu, Godot, Filament, Diligent.
- **Per-draw slot structs**: sokol_gfx `sg_bindings`, SDL_GPU, bgfx uniforms.

A pattern worth stating (our conclusion): **bindless and automatic tracking do not
mix**. NVRHI turns tracking off for descriptor tables. wgpu tracks every `binding_array`
element individually and caps their count. Diligent, SDL_GPU and LLGL keep bindless
narrow or absent. Every design that makes bindless the default ([Daxa][daxa],
[Wicked][wicked], [NoGraphicsAPI][nga-impl]) hands barriers back to the application or
to a graph. A tracker cannot see an index computed in a shader.

## Pipelines and shaders

No surveyed system removes the PSO. They shrink it, or manage it:

- **Shrink it.** NoGraphicsAPI keeps only shaders, raster and blend state, and attachment
  formats, with viewport, scissor and depth/stencil as command state. It also narrowed
  the PSO beyond the blog: triangle lists, fill mode and one sample are hard-coded
  ([implementation][nga-impl]). Vulkan offers `VK_EXT_shader_object` and extended dynamic
  state; Metal has always kept depth/stencil separate.
- **Manage it.** Unreal precaches PSOs when components load and skips draws whose PSO is
  not ready. Godot uses ubershaders plus background specialization (4.4) and shader
  baking on export (4.5). Filament compiles at most 64 variants per material offline and
  prewarms. bgfx hashes 64-bit state flags into native PSOs lazily. Wicked compiles at
  first use per render pass, and its author admits the hitches.

The blog calls the PSO explosion "the biggest problem we need to solve". The engine
evidence agrees on the size of the problem: two generations of PSO caches in Unreal, an
ubershader architecture in Godot. No one has removed it, because pipeline state that the
hardware compiles into shaders is still real.

**Shader toolchains** split by source language:

| Source language                    | Systems                                          | Pointers?                                                |
| ---------------------------------- | ------------------------------------------------ | -------------------------------------------------------- |
| HLSL → DXC (+ SPIRV-Cross for MSL) | NVRHI, Diligent, Wicked, Unreal, SDL_shadercross | No (HLSL has no pointer type)                            |
| Slang                              | NoGraphicsAPI, Daxa (optional)                   | Yes                                                      |
| GLSL → glslang → SPIR-V → …        | Filament, bgfx `shaderc`, sokol-shdc, Daxa       | `GL_EXT_buffer_reference` only                           |
| WGSL / naga                        | wgpu, blade                                      | No (no proposal in gpuweb)                               |
| House language                     | The Forge (FSL), bgfx, Niobium (`dlslc`)         | varies                                                   |
| **D → SPIR-V** (`ldc2-vulkan`)     | **sparkles**                                     | BDA in DCompute's ABI; not in the graphics `Cap` set yet |

A pointer-root design needs a source language with pointers. That excludes HLSL and WGSL
today, and it makes the shading language, not the driver, the first gate for sparkles
([baseline][baseline], [implementation § Relevance][nga-impl-relevance]).

## Synchronization

This is the most contested dimension, and the one where the evidence is richest.

**What the application sees:**

| Model                                 | Systems                                                                   |
| ------------------------------------- | ------------------------------------------------------------------------- |
| Nothing (implicit)                    | WebGPU, `wgpu`, SDL_GPU, sokol_gfx, bgfx, Filament                        |
| Automatic, per resource, opt-out      | NVRHI, Diligent (per call), LLGL (home layouts)                           |
| Derived from a graph                  | Unreal RDG, Godot (graph levels), Daxa `TaskGraph`, Filament `FrameGraph` |
| Explicit resource lists               | NRI, The Forge, `wgpu-hal`, Wicked, sparkles (sync1, per image)           |
| Explicit global (stage + access only) | NoGraphicsAPI, Daxa (C API), blade (inferred per pass), Metal 4           |

**What backends actually emit.** This is the survey's most consistent finding: layers
whose API takes resource lists often lower them to **global** barriers in their
backends.

- The Forge merges every buffer barrier into one `VkMemoryBarrier` on Vulkan, and records
  only flags on Metal.
- Wicked lowers memory and aliasing barriers to `ALL_COMMANDS → ALL_COMMANDS` on Vulkan,
  and every barrier to `barrierAfterStages(All, All)` on Metal 4.
- NRI's Metal 4 backend discards the resources and ORs the stages into one stage-only
  barrier.
- bgfx has shipped buffer sync on Vulkan with global stage-mask barriers for years.
- Godot's graph emits one merged global memory barrier per level. Its source records that
  per-buffer barriers have "not shown any significant improvement or shown to be even
  detrimental to performance".

**The evidence against going all the way:**

- kvark's July 2026 barrier study, cited in [blade][blade]: removing redundant barriers
  cut GPU time 29–32 % on an RTX 5070 and an RX 7900 XT. But it made independent work
  42.4 % _slower_ on a Radeon 780M. Narrowing scope by pass kind saved only 5–6.7 %.
  RADV makes a global barrier costlier than an image-scoped one.
- [Daxa][daxa] ships `amd_rdna3_4_image_barrier_fix`, on by default, because RDNA3/4
  hardware bugs "make image barriers still useful for cache flushes".
- `VK_KHR_unified_image_layouts` is enabled on RADV only for GFX11+ and not at all on
  ANV. Its proposal says image barriers "are still required for best performance on some
  hardware" ([native-apis][native]).
- NRI keeps `SharingMode::EXCLUSIVE` because it "may preserve attachment compression".

**Our reading:** global barriers are the right _default_ and match what production
backends already emit, and per-image barriers remain a needed _escape hatch_ on current
AMD and Intel. An API whose barrier takes stages and access plus an optional list of
images covers both. No surveyed system except the blog proposes removing the list
entirely, and the blog itself concedes decompression exceptions.

**Queues and timelines.** Timeline semaphores are universal in the native APIs, but many
layers still expose binary fences or nothing: The Forge, Wicked, Godot, SDL_GPU and
sparkles. Single-queue designs are common: wgpu, blade, SDL_GPU, sokol_gfx, LLGL. The
blog's GPU-memory split barriers are not implemented anywhere, NoGraphicsAPI included,
because Vulkan has no command with configurable comparison operations.

## Commands and submission

- **Transient command buffers** are near-universal: Metal, WebGPU, NoGraphicsAPI, Daxa,
  Wicked and SDL_GPU all record, submit and recycle. Persistent re-submission is not used
  by any surveyed system, which supports the blog's claim.
- **Multithreaded recording** varies. Unreal translates its RHI in parallel (up to 2×,
  5.5); bgfx records through 8 encoders; Godot ships with it off; sokol_gfx and LLGL are
  single-threaded, the latter with a `thread_local` current command buffer.
- **A driver or render thread**, decoupling the API from native submission: Filament
  (command stream ring buffer), bgfx (one frame of latency), Unreal (RHI thread).
- **Render passes** with load and store ops survive in every design, the blog's included.
  Subpasses survive where tile-based GPUs matter: Godot Mobile and Filament (mapped to
  framebuffer fetch on GL and Metal).
- **Indirect and GPU-driven work.** Address-based indirect arguments come from
  NoGraphicsAPI and the blog. The Forge's Visibility Buffer 2.0 rasterizes with compute
  only. The blog's claim that no API supports indirect root arguments is overstated:
  `VK_EXT_device_generated_commands` and D3D12 `ExecuteIndirect` can change push data and
  root addresses ([no-graphics-api][nga]).

## Presentation and device lifecycle

Presentation is outside most RHIs' scope. NVRHI leaves it to Donut; NoGraphicsAPI has
Win32 and `CAMetalLayer` only, and on Linux it is headless. Where presentation is
complete, it is a highlight: NRI's `NRISwapChain` covers Wayland, X11 and Android, with
present-wait 2, `LATEST_READY`, HDR and Reflex.

**Device loss is the field's most neglected dimension.**

- Fatal by design: Unreal, Godot, Wicked, bgfx ("terminate").
- Logged or ignored: NoGraphicsAPI (`assert_vk` compiles out in release), Diligent,
  SDL_GPU (only `SDL_GetError`).
- Recovered by resetting the application: The Forge (`RESET_TYPE_DEVICE_LOST`), Filament
  (recreate the `Engine`).

Sparkles is _ahead_ of every surveyed RHI here. Device-scoped objects are caches, the host
recovers without an event reaching the application, a loss storm stops the run, and
#829 adds `Canvas.generation()` for stale-handle detection ([baseline][baseline]). A
sparkles RHI should keep this as a first-class contract, not inherit the field's default.

## Hardware floor

| Floor                                                 | Systems                                                    | Reaches lavapipe? | Reaches MoltenVK?               | Reaches Android today? |
| ----------------------------------------------------- | ---------------------------------------------------------- | ----------------- | ------------------------------- | ---------------------- |
| GLES 3.0 / WebGL 2                                    | sokol_gfx, bgfx, Filament                                  | yes               | yes (or native Metal)           | yes                    |
| Vulkan 1.0–1.1                                        | SDL_GPU, Godot, `wgpu`, blade, bgfx Vulkan, **sparkles**   | yes               | yes                             | yes                    |
| Vulkan 1.2–1.3 + BDA + descriptor indexing            | NRI, NVRHI, Daxa, Wicked, sokol Vulkan (descriptor buffer) | yes               | partial (no descriptor buffer)  | partial                |
| Vulkan 1.4 + `VK_EXT_descriptor_heap` + mesh; Metal 4 | NoGraphicsAPI                                              | yes (Mesa 26.2+)  | **no** (Metal 4 native instead) | **≈ 2 %** of reports   |

Coverage, from gpuinfo (one-year window, fetched 2026-12-11; see [native-apis][native]):
BDA 91.3 %, descriptor buffer 37.4 %, mesh shaders 19.7 %, unified layouts 14.9 % (Android
4.7 %), descriptor heap 12.5 % (Android 1.96 %). On Mesa, descriptor heap ships on ANV,
lavapipe, RADV and Venus, not on NVK, Turnip or PanVK.

Two findings matter for sparkles:

- **lavapipe is not the obstacle.** Since Mesa 26.2 it implements every NoGraphicsAPI
  requirement, so CI screenshots could follow a heap-based design
  ([implementation][nga-impl]).
- **MoltenVK and Android are.** MoltenVK has no descriptor heap, is in community
  best-effort maintenance, and KosmicKrisp (Vulkan on Metal 4, 1.4-conformant
  September 2026) has no heap either. The sparkles reference phone (Adreno 660) ships a
  Vulkan 1.1 driver. A NoGraphicsAPI-floor RHI would need a native Metal 4 backend for
  Apple and a fallback tier for Android.

## Tooling and validation

Own validation layers are common in the C-ABI and cross-API layers: NRI (about 970
argument checks, no state tracking), NVRHI, sokol_gfx (469 `VALIDATE_*` items with stable
ids), LLGL (`Dbg*` proxies). The engines invest in diagnosis instead: Unreal breadcrumbs,
DRED and Aftermath, and the RDG viewer. Pointer-based designs move validation into the
shader debugger. The blog argues pointer chains are debuggable with symbols and that
replay needs capture-replay addresses. Whether RenderDoc supports `VK_EXT_descriptor_heap`
is unverified ([implementation][nga-impl]).

## Overhead

Published numbers are scarce, and none of them is a neutral cross-RHI benchmark:

- wgpu's record-and-submit CPU time is 1.3–5.9× blade's (kvark's 2026 study), and
  5–10 % typical / about 2× worst case over raw `wgpu-hal` (see the
  [Vulkan tree][vk-wgpu]).
- blade's Vulkan `bind()` allocates a descriptor set per call: about 18–23 K dynamic
  draws against `wgpu-hal`'s 60 K in bunnymark.
- NRI's README claims NVRHI was "3–8× slower on the CPU", a vendor claim with no
  published method.
- Godot's automatic graph barriers cut frame time 5–15 % against its previous per-command
  barriers.
- NoGraphicsAPI publishes no numbers; its root benchmark was removed.

The structural costs are clear even without benchmarks: hash lookups per resource use
(NVRHI), per-element tracking (wgpu), hashing state into PSOs at draw time (bgfx, Vulkan
backends generally), and descriptor-set allocation per bind (blade). A root pointer plus a
heap index costs one push of 8 bytes per draw. That is the floor any design can reach.

## API surface and D bindability

| System                 | Public API size (lines, per deep-dive)      | Interface shape                          | From D                                            |
| ---------------------- | ------------------------------------------- | ---------------------------------------- | ------------------------------------------------- |
| No Graphics API (blog) | about 150 (sketch; not compilable)          | C-style                                  | n/a                                               |
| NoGraphicsAPI          | 835 (`NoGraphicsAPI.hpp`)                   | C++20 namespace, `enum class`, `Span<T>` | needs a ~65-function `extern "C"` shim            |
| Daxa                   | 2,797 (C) / 4,325 (C++)                     | real C ABI; TaskGraph C++-only           | ImportC-able core                                 |
| NRI                    | 3,099 core + 2,874 extensions               | C function tables by name                | ImportC type-checks (DMD 2.115, LDC 1.43)         |
| `webgpu.h`             | 6,774 (2,499 without comments)              | C, refcounted, `nextInChain`             | bindbc-wgpu (stale, wgpu-native 25–27 era)        |
| SDL_GPU                | `SDL_gpu.h` (see deep-dive)                 | C                                        | bindbc-sdl `sdl/gpu.d` (LGPL-3.0+ since 2.4.4)    |
| sokol_gfx              | 31,242 (single header, with implementation) | C, global context                        | official sokol-d, generated                       |
| bgfx                   | C99 header, 226 functions                   | C99 + vtable interface                   | in-tree `bindings/d` (C++ API); bindbc-bgfx stale |
| LLGL                   | generated C99 wrapper                       | C, `thread_local` current command buffer | ImportC; fiber hazard                             |
| Diligent               | same headers compiled as C                  | COM-style vtables + macros               | bindable; defaults lost                           |
| NVRHI                  | 5,607                                       | C++ virtuals, `RefCountPtr`, STL         | C shim needed                                     |
| Wicked                 | 2,899                                       | C++ virtuals, `shared_ptr`               | not practical                                     |
| `wgpu-hal`, blade      | 3,372 (`lib.rs` traits) / —                 | Rust traits                              | not practical (only through `webgpu.h`)           |

The [D landscape][d] adds one D-native design, Niobium (Inochi2D): Vulkan and Metal,
Metal-shaped encoders, a stage-only `insertBarrier`, its own shader compiler, no release
and a single maintainer. No D binding exists for NVRHI, Diligent, The Forge, NRI or
LLGL.

---

## The consensus standard

What every modern design (post-2020, bindless-capable) agrees on, without exception
among the systems that target that hardware:

1. **Transient command buffers**, recycled by a timeline value.
2. **Dynamic rendering** with load and store ops; no Vulkan 1.0 render-pass objects.
3. **Bindless heap indices** for textures in the common path, with `NonUniformResourceIndex`
   discipline.
4. **Dynamic viewport, scissor and depth/stencil**; a PSO that holds only what hardware
   compiles in.
5. **Global barriers as the common case**, whatever the API surface says.
6. **Persistent mapping** for buffers where ReBAR or UMA allows; staging for textures.
7. **One shading language** compiled offline per backend, never runtime-compiled.

And what remains **contested**:

- **Pointers vs. typed descriptors for buffers.** Pointers in NoGraphicsAPI, Daxa and
  CUDA; descriptors in everything HLSL- or WGSL-based. The shading language decides it.
- **Resource lists in barriers.** Global by default, with lists as an escape hatch,
  against lists as the API (NRI, The Forge, Wicked).
- **Who tracks.** The application, a graph, or the RHI.
- **Floor.** Universal reach (SDL_GPU, sokol_gfx, bgfx) against the modern subset
  (NoGraphicsAPI, Daxa).

## Verdict on the No Graphics API thesis

Our synthesis of the evidence the deep-dives collected:

| Claim                                                           | Verdict                       | Evidence                                                                                                                                      |
| --------------------------------------------------------------- | ----------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------- |
| Most retained objects are unnecessary on modern hardware        | **Supported**                 | Daxa, NoGraphicsAPI and Metal 4 run without them; `VK_EXT_descriptor_heap` removes sets and pipeline layouts                                  |
| One root pointer per draw replaces binding APIs                 | **Supported (implemented)**   | NoGraphicsAPI on Vulkan (push address) and Metal 4 (argument table)                                                                           |
| A 32-bit index into one texture heap                            | **Supported, converging**     | SM 6.6, `VK_EXT_descriptor_heap`, Metal 4 argument tables, WebGPU's draft; coverage is still 12.5 %                                           |
| Hardware doesn't care about individual resources                | **Mostly; exceptions remain** | Production backends lower to global; but RDNA3/4 image-barrier fix (Daxa), the 780M regression and RADV costs (blade study)                   |
| Layout transitions are no longer needed                         | **Partly**                    | Unified layouts only on RADV GFX11+, not on ANV or RDNA2; the proposal itself says some architectures need changes                            |
| Persistent command buffers are worthless                        | **Supported**                 | No surveyed system re-submits command buffers                                                                                                 |
| The PSO can shrink to minimal baked state                       | **Supported in direction**    | Dynamic state and shader objects; engines still need precaching, and the implementation narrowed the PSO further                              |
| GPU-memory split barriers                                       | **Not implementable today**   | Not in NoGraphicsAPI: no Vulkan equivalent                                                                                                    |
| BDA "is not part of core Vulkan 1.4"                            | **Wrong**                     | Core since 1.2; the author acknowledged the error                                                                                             |
| No API supports indirect root arguments                         | **Overstated**                | `VK_EXT_device_generated_commands`, D3D12 `ExecuteIndirect`                                                                                   |
| Min spec includes RDNA2, Intel Alchemist, Mali-G710, Adreno 650 | **Not met by drivers**        | Windows RDNA2 and Arc lack descriptor heap; Turnip and PanVK lack heap and mesh; Android coverage about 2 %                                   |
| ~150-line API                                                   | **Sketch only**               | The header is pseudo-code (undefined `GpuRenderPassDesc`, …); the implementation's public header is 835 lines without device creation helpers |

In short, the thesis's **direction** is confirmed by where Khronos, Microsoft and Apple
went in 2021–2026. Its **floor** is ahead of today's drivers by roughly one hardware and
driver generation on mobile and on some desktop parts. Its **absolutism** on barriers is
softened by measurements on AMD.

---

## Delta: sparkles today vs. the field

| Capability             | Field consensus / best in class                | No Graphics API                 | sparkles today ([baseline][baseline])                                  | Gap                                    |
| ---------------------- | ---------------------------------------------- | ------------------------------- | ---------------------------------------------------------------------- | -------------------------------------- |
| An RHI layer at all    | every surveyed renderer has one                | the API is the layer            | none: raw Vulkan via ImportC, one consumer (the canvas)                | **the whole layer**                    |
| Backends               | Vulkan + Metal (+ D3D12)                       | Vulkan 1.4, Metal 4             | Vulkan only; MoltenVK on macOS                                         | Metal backend; MoltenVK is end-of-life |
| Memory                 | heaps or address-only buffers, persistent map  | app-partitioned heaps, pointers | frame arena, staging only                                              | ReBAR/UMA path; no pointers            |
| Binding                | global heap + push constants                   | root pointer + heap index       | per-frame sets, 3 images + 2 samplers; runs break on image change      | heap; batching across images           |
| Pipelines              | dynamic state, offline shaders, pipeline cache | minimal PSO                     | (see baseline)                                                         | pipeline cache, PSO policy             |
| Shaders                | one language, offline                          | Slang with pointers             | D → SPIR-V; `Cap` set lacks storage buffers, arrays, pointers, int64   | **shader vocabulary first**            |
| Sync                   | global default + image escape hatch; timelines | global only                     | sync1 per-image barriers; binary semaphores; one queue                 | sync2, timelines                       |
| Commands               | transient, per-thread pools, dynamic rendering | transient                       | one queue, 2 frames in flight; Vulkan 1.1 floor (no dynamic rendering) | dynamic rendering needs a 1.3 tier     |
| Presentation & pacing  | NRI-class swapchain (present-wait 2, …)        | out of scope                    | present-wait or FIFO; `FramePacing` (#829)                             | in good shape                          |
| Device loss            | mostly fatal                                   | not addressed                   | **recovered silently; loss storm; `generation()` (#829)**              | **sparkles leads**                     |
| Software rasterizer CI | rare                                           | n/a                             | lavapipe readback and screenshot tests                                 | keep; lavapipe supports heap designs   |
| Text                   | engine-specific                                | n/a                             | canvas shapes codepoints; glyph-run IR approved, not built             | glyph-run IR (UI-Q9 round 4)           |

## Implications for a sparkles RHI

This section frames the options the evidence leaves; the decision belongs in a spec.

**Option A: bind an existing C-ABI RHI.** The candidates that bind from D are SDL_GPU
(bindbc-sdl), `webgpu.h` (wgpu-native or Dawn), sokol_gfx (sokol-d), NRI (ImportC) and
LLGL (ImportC). Each would discard sparkles' D → SPIR-V shader pipeline or force it through
SPIR-V passthrough, and each would inherit that layer's device-loss weakness. SDL_GPU and
WebGPU forbid the bindless and pointer direction outright. NRI is the closest in spirit
(thin, explicit, heap extension, NRISwapChain), but its API churns with nearly every
release.

**Option B: a D-native thin RHI in the No Graphics API shape.** Heaps, pointers, root
arguments, global barriers with an image escape hatch, timelines, transient command
buffers, with Vulkan first and Metal 4 second. This is the design the evidence favours for
the 2027+ hardware floor. Its blockers are concrete and ordered: (1) the D shader
vocabulary needs storage buffers, arrays and physical pointers; (2) Android and
MoltenVK lack descriptor heap; (3) the native arm needs a Metal 4 backend to leave
MoltenVK.

**Option C: two tiers behind one D API.** Expose NGA-shaped concepts (heap indices, root
structs, global barriers), and implement them on a **modern tier** (descriptor heap, BDA,
unified layouts) and a **baseline tier** (Vulkan 1.1–1.3: one update-after-bind global set
as Daxa and Wicked use, push-constant roots, per-image barriers where layouts require them).
Daxa and Wicked show the baseline tier is practical. NRI shows one API can carry both
descriptor-set and heap paths. lavapipe exercises both tiers in CI. This option keeps
today's platforms (the Adreno 660 phone, MoltenVK) while letting new code be written
against the NGA model.

Our recommendation from the evidence is **Option C, built toward B**. It is the only
option that keeps every platform sparkles ships on today while adopting the model the
native APIs are converging on. The 2D canvas ([baseline § requirements][baseline-req]) and
`apps/text-demos` are the natural first workload and acceptance test, because they need
none of the hard parts (no compute, no mesh, no ray tracing) and all of the common ones:
atlas uploads, many small quads, images, readback and device loss.

## Sources

The deep-dives' own `Sources` sections carry the primary citations; this page cites only
the deep-dives. Key external anchors:

- [No Graphics API][nga-blog] — Sebastian Aaltonen, December 16, 2025.
- [`sebbbi/NoGraphicsAPI`][nga-repo] at `ffd9f2ab`, 2026-10-19.
- gpuinfo.org coverage and Mesa `features.txt`, both via [native-apis][native].

<!-- References -->

[nga]: ./no-graphics-api/
[nga-impl]: ./no-graphics-api/implementation.md
[nga-impl-relevance]: ./no-graphics-api/implementation.md#relevance-to-sparkles
[nga-blog]: https://sebastianaaltonen.com/blog/no-graphics-api/
[nga-repo]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
[native]: ./native-apis.md
[baseline]: ./sparkles-baseline.md
[baseline-req]: ./sparkles-baseline.md#requirements-from-current-consumers
[d]: ./d-landscape.md
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[nri]: ./nri.md
[nvrhi]: ./nvrhi.md
[webgpu]: ./webgpu.md
[wgpu]: ./wgpu.md
[sdl]: ./sdl-gpu.md
[sokol]: ./sokol-gfx.md
[bgfx]: ./bgfx.md
[diligent]: ./diligent.md
[forge]: ./the-forge.md
[llgl]: ./llgl.md
[daxa]: ./daxa.md
[blade]: ./blade.md
[wicked]: ./wicked-engine.md
[unreal]: ./unreal-rhi.md
[godot]: ./godot-rendering-device.md
[filament]: ./filament-backend.md
[vk-wgpu]: ../vulkan/rust-wgpu.md
