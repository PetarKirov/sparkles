# Render Hardware Interfaces

A survey of Render Hardware Interfaces (RHIs): the layers renderers are written against
instead of Vulkan, Direct3D 12, Metal or WebGPU. It covers cross-API libraries, engine
RHIs, the portable native APIs, and Sebastian Aaltonen's
[No Graphics API][nga] proposal together with its implementation. The survey
informs [`sparkles:rhi`][rhi-spec], the D library specified to replace today's
single-backend Vulkan stack ([baseline][baseline]).

No Graphics API is the survey's primary interest, and every other subject is measured
against it on equal terms. The survey looks for evidence _against_ its claims as hard as
for evidence in favour, and it reports where rival designs are stronger.

This survey answers six questions:

1. **Does modern hardware still need the retained objects today's APIs require?**
   Buffer objects, descriptor sets, pipeline layouts, resource-list barriers and image
   layouts are the main cases. Weighed claim by claim in the
   [verdict on the No Graphics API thesis][verdict]; the proposal in
   [no-graphics-api][nga], its Vulkan 1.4 / Metal 4 implementation in
   [implementation][nga-impl].
2. **How far have the native APIs already moved that way?** Vulkan's 2026 descriptor heap
   and device-address commands, D3D12's SM 6.6 heaps and Enhanced Barriers, Metal 4.
   Includes driver coverage on desktop, Mesa, MoltenVK and Android. See
   [native-apis][native].
3. **What do production RHIs expose, and what do their backends actually emit?** See
   the per-dimension [comparison][comparison], in particular
   [synchronization][cmp-sync]: resource-list APIs routinely lower to global barriers.
4. **What does each level of abstraction cost?** Tracking, hashing and per-bind
   allocation, against the floor one root pointer per draw reaches. See
   [comparison § overhead][cmp-overhead].
5. **Which hardware and platforms does each design give up?** sparkles runs on
   lavapipe, MoltenVK and an Adreno 660 phone. See [comparison § hardware
   floor][cmp-floor].
6. **What can sparkles reuse from D, and what must it build?** Bindings, D-native
   designs, and the D → SPIR-V shader path. See [d-landscape][d], the
   [delta table][delta] and the [implications][implications].

> [!NOTE]
> This tree studies its subjects as **API designs**. The sibling
> [Vulkan bindings & wrappers][vk-tree] tree studies several of the same projects (NVRHI,
> Daxa, blade, wgpu, vuk, Granite) as _Vulkan wrappers_: synchronization correctness, type
> safety and binding generation. The deep-dives here link there instead of repeating it.
> Shading languages are surveyed in [shading-languages][sl-tree].

**Last reviewed:** December 11, 2026

---

## Master Catalog

One row per subject. **Tier** is the ladder defined in
[concepts § abstraction tiers][c-tiers]. **Barriers** is what the application sees, not
what the backend emits (see [comparison § synchronization][cmp-sync]).

| Subject                        | Language       | Tier                        | Backends                                       | Binding                                   | Barriers                              | Revision surveyed       | Link                          |
| ------------------------------ | -------------- | --------------------------- | ---------------------------------------------- | ----------------------------------------- | ------------------------------------- | ----------------------- | ----------------------------- |
| **No Graphics API** (proposal) | C-style sketch | native-API proposal         | none (paper design)                            | root pointer + 32-bit texture-heap index  | global stage masks + GPU-memory split | blog of 2025-12-16      | [no-graphics-api][nga]        |
| **NoGraphicsAPI**              | C++20          | thin cross-API              | Vulkan 1.4 + heap + mesh; Metal 4              | root pointer; app-owned heaps             | global                                | `ffd9f2ab` (2026-10-19) | [implementation][nga-impl]    |
| **Native APIs, 2023–2026**     | C / ObjC / IDL | native API                  | Vulkan, D3D12, Metal 4, WebGPU                 | heaps converging                          | explicit (Vulkan, D3D12, Metal 4)     | Vulkan-Docs `a8b088a3`  | [native-apis][native]         |
| **WebGPU** / `webgpu.h`        | IDL / C        | native API (portable)       | D3D12, Metal, Vulkan; compat D3D11, GLES 3.1   | bind groups; bindless draft               | none (usage scopes)                   | gpuweb `e868a14c`       | [webgpu][webgpu]              |
| **NRI**                        | C / C++        | thin cross-API              | D3D11/12, Vulkan, Metal 4, WebGPU (exp.)       | sets/pools; `NRIDescriptorHeap`           | resource lists + global               | `b42df217` (2026-12-07) | [nri][nri]                    |
| **The Forge**                  | C99 / C++      | thin cross-API              | D3D12, Vulkan, Metal, consoles                 | unified root signature                    | resource lists                        | `cd504689` (2026-08-27) | [the-forge][forge]            |
| **blade**                      | Rust           | thin cross-API              | Vulkan, Metal, GLES                            | named shader-data structs                 | inferred global per pass              | `3a7be75e` (2026-12-07) | [blade][blade]                |
| **Daxa**                       | C++ / C        | bindless-first Vulkan       | Vulkan 1.3                                     | global id-indexed set + push constant     | global; `TaskGraph`                   | `fbfb358c` (2026-11-20) | [daxa][daxa]                  |
| **wgpu** / `wgpu-hal`          | Rust           | tracked over thin           | Vulkan, Metal, D3D12, GLES, browsers           | bind groups; `binding_array`              | none / per-resource (`hal`)           | `866211c6` (2026-12-10) | [wgpu][wgpu]                  |
| **NVRHI**                      | C++            | tracked cross-API           | D3D12, Vulkan 1.3                              | binding layouts and sets                  | automatic, opt-out                    | `648f7451` (2026-11-12) | [nvrhi][nvrhi]                |
| **Diligent Engine**            | C++ / C        | tracked cross-API           | D3D11/12, Vulkan, GL, WebGPU, Metal (closed)   | resource signatures, SRBs                 | per call: auto / verify / manual      | `18dc3f98` (2026-12-09) | [diligent][diligent]          |
| **SDL_GPU**                    | C              | tracked cross-API           | Vulkan, D3D12, Metal (+WebGPU in tree)         | fixed slots per stage                     | none (`cycle`)                        | `4578269d` (2026-12-11) | [sdl-gpu][sdl]                |
| **LLGL**                       | C++ / C99      | tracked cross-API           | D3D11/12, Vulkan, GL family, Metal             | pipeline layouts, resource heaps          | automatic home layouts                | `301c10a6` (2026-12-06) | [llgl][llgl]                  |
| **sokol_gfx**                  | C              | immediate / legacy          | GL, GLES3, D3D11, Metal, WebGPU, Vulkan (exp.) | per-draw `sg_bindings`                    | none                                  | `55481695` (2026-12-07) | [sokol-gfx][sokol]            |
| **bgfx**                       | C++ / C99      | immediate / legacy          | 8+ incl. consoles                              | named uniforms, 16 samplers               | none (sort keys)                      | `695330f3` (2026-10-27) | [bgfx][bgfx]                  |
| **Unreal RHI** ⚠️ docs only    | C++            | engine                      | D3D12/11, Vulkan, Metal, GLES, consoles        | shader parameter structs; bindless opt-in | RDG-derived                           | public docs, 2026-12    | [unreal-rhi][unreal]          |
| **Godot `RenderingDevice`**    | C++            | engine                      | Vulkan, D3D12, Metal                           | uniform sets                              | automatic graph levels                | `8f2e46bc` (2026-11-25) | [godot][godot]                |
| **Filament backend**           | C++            | engine                      | GL/GLES, Vulkan, Metal, WebGPU                 | ≤ 4 descriptor sets                       | none (`FrameGraph`)                   | `4e2df5e2` (2026-10-26) | [filament][filament]          |
| **Wicked Engine `wiGraphics`** | C++            | engine                      | D3D12, Vulkan, Metal 4                         | bindless by default                       | resource lists                        | `42f03d3b` (2026-12-10) | [wicked-engine][wicked]       |
| **D landscape**                | D              | survey across tiers         | bindings + Niobium (Vulkan, Metal)             | varies                                    | varies                                | 2026-12-11              | [d-landscape][d]              |
| **sparkles today**             | D              | not an RHI (single backend) | Vulkan (MoltenVK on macOS)                     | per-frame sets, 3 images + 2 samplers     | per-image sync1                       | `main`, 2026-12-11      | [sparkles-baseline][baseline] |

---

## Taxonomy

### By binding model

| Binding model (see [concepts][c-binding]) | Subjects                                                                                           |
| ----------------------------------------- | -------------------------------------------------------------------------------------------------- |
| Root pointer to application memory        | [No Graphics API][nga], [NoGraphicsAPI][nga-impl]                                                  |
| Global heap / set + push-constant indices | [Daxa][daxa], [Wicked][wicked], [NRI][nri] (heap extension), Unreal (opt-in)                       |
| Root / resource signatures                | [The Forge][forge], [Diligent][diligent]                                                           |
| Descriptor sets / bind groups             | [NVRHI][nvrhi], [WebGPU][webgpu], [wgpu][wgpu], [Godot][godot], [Filament][filament], [LLGL][llgl] |
| Named reflection structs                  | [blade][blade]                                                                                     |
| Slots                                     | [SDL_GPU][sdl], [sokol_gfx][sokol], [bgfx][bgfx], [sparkles][baseline]                             |

### By synchronization model

| What the application expresses (see [concepts][c-barriers]) | Subjects                                                                                          |
| ----------------------------------------------------------- | ------------------------------------------------------------------------------------------------- |
| Stages and access only (global)                             | [NoGraphicsAPI][nga-impl], [Daxa][daxa], [blade][blade] (inferred)                                |
| Resource lists                                              | [NRI][nri], [The Forge][forge], `wgpu-hal` ([wgpu][wgpu]), [Wicked][wicked], [sparkles][baseline] |
| Automatic per-resource tracking                             | [NVRHI][nvrhi], [Diligent][diligent], [LLGL][llgl], [SDL_GPU][sdl]                                |
| Render graph                                                | [Unreal][unreal], [Godot][godot], [Daxa][daxa] `TaskGraph`, [Filament][filament]                  |
| Nothing (implicit)                                          | [WebGPU][webgpu], `wgpu`, [sokol_gfx][sokol], [bgfx][bgfx]                                        |

### By interface (from D)

| Interface              | Subjects                                                                                                                             |
| ---------------------- | ------------------------------------------------------------------------------------------------------------------------------------ |
| C ABI, bindable today  | [SDL_GPU][sdl], [sokol_gfx][sokol], [`webgpu.h`][webgpu], [NRI][nri], [LLGL][llgl], [Daxa][daxa], [Diligent][diligent], [bgfx][bgfx] |
| C++ only (shim needed) | [NoGraphicsAPI][nga-impl], [NVRHI][nvrhi], [Wicked][wicked], [The Forge][forge] (C99, but backend-dependent ABI)                     |
| Rust only              | [blade][blade], `wgpu-hal` ([wgpu][wgpu])                                                                                            |
| Engine-internal        | [Unreal][unreal], [Godot][godot], [Filament][filament]                                                                               |

### By hardware floor

| Floor (see [concepts][c-floor])              | Subjects                                                                           |
| -------------------------------------------- | ---------------------------------------------------------------------------------- |
| GLES 3.0 / WebGL 2                           | [sokol_gfx][sokol], [bgfx][bgfx], [Filament][filament]                             |
| Vulkan 1.0–1.1 / D3D12 FL 11                 | [SDL_GPU][sdl], [Godot][godot], [wgpu][wgpu], [blade][blade], [sparkles][baseline] |
| Vulkan 1.2–1.3 + BDA / descriptor indexing   | [NRI][nri], [NVRHI][nvrhi], [Daxa][daxa], [Wicked][wicked]                         |
| Vulkan 1.4 + descriptor heap + mesh; Metal 4 | [NoGraphicsAPI][nga-impl]                                                          |

---

## Milestones

| Date          | Event                                                                                             | Source                     |
| ------------- | ------------------------------------------------------------------------------------------------- | -------------------------- |
| 2015–2016     | Direct3D 12 (2015) and Vulkan 1.0 (2016) ship the explicit model: PSOs, descriptor sets, barriers | [native-apis][native]      |
| 2020          | Vulkan 1.2 makes buffer device address and timeline semaphores core                               | [native-apis][native]      |
| 2021          | D3D12 Shader Model 6.6: `ResourceDescriptorHeap`, the first native global heap                    | [native-apis][native]      |
| 2022-11-18    | D3D12 Enhanced Barriers                                                                           | [native-apis][native]      |
| 2023-12-20    | Godot splits `RenderingDevice` from `RenderingDeviceDriver` (PR #83452)                           | [godot][godot]             |
| 2024-03-11    | D3D12 GPU upload heaps (ReBAR as a heap type)                                                     | [native-apis][native]      |
| 2024-07-01    | Evan Hemsley's "Layers All The Way Down": the SDL_GPU design rationale                            | [sdl-gpu][sdl]             |
| 2024-10-21    | Filament adds descriptor sets (`v1.55.0`)                                                         | [filament][filament]       |
| 2024-12-19    | WebGPU Candidate Recommendation snapshot                                                          | [webgpu][webgpu]           |
| 2025 (June)   | Metal 4 announced at WWDC25: untracked resources, stage barriers, argument tables                 | [native-apis][native]      |
| 2025 (mid) ⚠️ | `VK_KHR_unified_image_layouts` ("So long, image layouts"); date via a repost                      | [native-apis][native]      |
| 2025-08-08    | `VK_KHR_shader_untyped_pointers` published                                                        | [native-apis][native]      |
| 2025-12-01    | sokol_gfx's experimental Vulkan backend, on `VK_EXT_descriptor_buffer`                            | [sokol-gfx][sokol]         |
| 2025-12-16    | **"No Graphics API"** published                                                                   | [no-graphics-api][nga]     |
| 2025-12-17    | wgpu v28 adds mesh shaders                                                                        | [wgpu][wgpu]               |
| 2026-01-23    | **`VK_EXT_descriptor_heap`** and Vulkan Roadmap 2026; `VK_EXT_descriptor_buffer` deprecated by it | [native-apis][native]      |
| 2026-03-13    | `VK_KHR_device_address_commands` published                                                        | [native-apis][native]      |
| 2026-07       | kvark's barrier study: global barriers measured on NVIDIA and AMD                                 | [blade][blade]             |
| 2026-08-05    | Mesa 26.2: descriptor heap on RADV, ANV and lavapipe                                              | [implementation][nga-impl] |
| 2026-08-12    | The Forge 1.64; development continues on Codeberg                                                 | [the-forge][forge]         |
| 2026-09-04    | **NoGraphicsAPI** open-sourced (Vulkan 1.4 + Metal 4)                                             | [implementation][nga-impl] |
| 2026-09       | KosmicKrisp (Vulkan on Metal 4) Vulkan 1.4 conformant; MoltenVK moved to best-effort maintenance  | [native-apis][native]      |
| 2026-10-28    | D3D12 fence barriers tier 1 retail                                                                | [native-apis][native]      |
| 2026-10-30    | NRI v191: native Metal 4 backend and `NRIDescriptorHeap`                                          | [nri][nri]                 |
| 2026-11-12    | NVRHI removes its D3D11 backend                                                                   | [nvrhi][nvrhi]             |

⚠️ marks a date taken from a secondary source.

---

## Quick navigation

**Start here:** [concepts][concepts] for the vocabulary, then the [comparison][comparison]
for the synthesis.

**"I want to understand No Graphics API":** [the proposal][nga] →
[the implementation][nga-impl] → [native-apis][native] (how far the real APIs went) →
[comparison § verdict][verdict].

**"I want the strongest alternatives to it":**

- Tracked and safe: [wgpu][wgpu] and [WebGPU][webgpu], [NVRHI][nvrhi].
- Minimal and portable: [SDL_GPU][sdl], [sokol_gfx][sokol].
- What engines chose: [Unreal][unreal], [Godot][godot], [Filament][filament].

**"I want designs close to it that ship today":** [Daxa][daxa], [Wicked Engine][wicked],
[blade][blade], [NRI][nri]'s heap extension.

**"I'm designing the sparkles RHI":** [sparkles-baseline][baseline] (what exists, and the
consumers' requirements) → [d-landscape][d] → [comparison § delta][delta] →
[comparison § implications][implications].

---

## Sources

- [No Graphics API][nga-blog] — Sebastian Aaltonen, December 16, 2025.
- Local clones at the revisions in the [Master Catalog](#master-catalog); each deep-dive
  pins its citations to those SHAs.
- [Vulkan bindings & wrappers][vk-tree], the sibling survey.

<!-- References -->

[rhi-spec]: ../../specs/rhi/SPEC.md
[nga]: ./no-graphics-api/
[nga-impl]: ./no-graphics-api/implementation.md
[nga-blog]: https://sebastianaaltonen.com/blog/no-graphics-api/
[native]: ./native-apis.md
[baseline]: ./sparkles-baseline.md
[d]: ./d-landscape.md
[concepts]: ./concepts.md
[comparison]: ./comparison.md
[cmp-sync]: ./comparison.md#synchronization
[cmp-overhead]: ./comparison.md#overhead
[cmp-floor]: ./comparison.md#hardware-floor
[verdict]: ./comparison.md#verdict-on-the-no-graphics-api-thesis
[delta]: ./comparison.md#delta-sparkles-today-vs-the-field
[implications]: ./comparison.md#implications-for-a-sparkles-rhi
[c-tiers]: ./concepts.md#abstraction-tiers
[c-binding]: ./concepts.md#binding-models
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-floor]: ./concepts.md#hardware-baseline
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
[vk-tree]: ../vulkan/
[sl-tree]: ../shading-languages/
