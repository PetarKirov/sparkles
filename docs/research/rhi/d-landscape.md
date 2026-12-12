# RHI and GPU-abstraction options in D

Every route a D program has to the GPU above the raw binding, as of December 2026: bindings to cross-API layers (wgpu-native, sokol_gfx, bgfx, SDL_GPU), D-native abstraction layers (Niobium, gfx-d, Hipreme Engine's renderer, pukan), engines with their own renderers (Dagon, Dawnforge, Inochi2D), the platform bindings beneath them (Vulkan, Metal, Direct3D), and the shader side (DCompute and D→SPIR-V) — with maintenance status measured, not assumed.

| Field             | Value                                                                                                                                                                                                                                                    |
| ----------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | D (bindings over C, C++ via C APIs, Objective-C via `extern(Objective-C)`, and Rust via wgpu-native's C ABI)                                                                                                                                             |
| License           | per project — BSL-1.0 dominates; zlib (sokol-d, raylib-d), MIT (wgpu-d, gfx-d, Dawnforge), BSD-2-Clause (Inochi2D), CC-BY-4.0 (Hipreme Engine), LGPL-3.0-or-later (bindbc-sdl from 2.4.4)                                                                |
| Repository        | one per subject; every GitHub link below is pinned to the HEAD SHA read with `git ls-remote <url> HEAD` on 2026-12-11                                                                                                                                    |
| Documentation     | [code.dlang.org][dub-registry] package pages (versions, dates and download counts read through its `/api/packages/<name>/info` and `/stats` endpoints on 2026-12-11)                                                                                     |
| Key authors       | Timur Gafarov (`gecko0307`: bindbc-wgpu, Dagon, dlib), `floooh` and `kassane` (sokol-d), Luna Nielsen (Inochi2D: Niobium, nuvk, metal-d), `MrcSnm` (Hipreme Engine), `rtbo` (gfx-d), others per entry (GitHub handles where a full name was not checked) |
| Category          | survey across tiers: [thin cross-API layer][tiers], [tracked cross-API RHI][tiers], [immediate/legacy-style layer][tiers], engine renderers, and bindings below every tier                                                                               |
| Backends          | collectively Vulkan, Metal, D3D11/12, OpenGL/GLES/WebGL, WebGPU; no single D-native layer covers all                                                                                                                                                     |
| Hardware floor    | inherited from the wrapped layer (see each entry)                                                                                                                                                                                                        |
| Revision surveyed | per entry; survey date 2026-12-11                                                                                                                                                                                                                        |

> [!NOTE]
> A thematic survey, not a single-project deep-dive. The metadata table and the closing
> sections are kept; `How it works` becomes a [master catalog](#master-catalog) and short
> per-project entries; the fixed spine is condensed into one
> [comparison along the spine](#comparison-along-the-spine) for the three options that
> are real candidates for sparkles. Vulkan bindings as such are covered by the
> [ErupteD deep-dive][d-erupted]; this page only updates their status.

---

## Overview

### What it solves

A D project that wants a GPU abstraction instead of writing one has, in principle, three options: bind an existing C/C++/Rust RHI, adopt a D-native one, or take an engine's renderer. This page measures each option on what a sparkles RHI would need from it — backends, binding style (dynamic loading, static linking, ImportC, generated or hand-written), how far behind upstream it is, and whether anyone is maintaining it.

### Design philosophy

There is no shared philosophy across the field, but two patterns dominate. The [BindBC][bindbc-loader] family — `@nogc nothrow`, BetterC-compatible, statically or dynamically loaded — is the de facto binding convention, and its README phrasing recurs: bindbc-bgfx "provides a set of both static and dynamic D bindings to bgfx … compatible with `@nogc` and `nothrow`, and can be compiled with BetterC compatibility" ([README][bgfx-readme]). Generated bindings come from the upstream project's own generator where one exists: sokol's `gen_d.py` and bgfx's `bindings-d.lua`. The only D-native layer under active development states its aim as ([Niobium README][niobium-readme]):

> "Niobium is a middle-level graphics API, built as a translation layer atop other graphics APIs such as Metal and Vulkan."

---

## Master catalog

Status verdicts: **active** (commits and releases in the last ~3 months), **maintained-slow** (releases in bursts, behind upstream), **stale** (no release in over a year), **dead** (no activity in years). "dl" is total / last-30-day downloads on code.dlang.org.

| Project                              | Wraps / is                                          | Binding style                                       | Tracks                                           | Last commit                         | Last release                 | dl            | Status                                |
| ------------------------------------ | --------------------------------------------------- | --------------------------------------------------- | ------------------------------------------------ | ----------------------------------- | ---------------------------- | ------------- | ------------------------------------- |
| [bindbc-wgpu][bindbc-wgpu]           | wgpu-native (`webgpu.h` + `wgpu.h`)                 | BindBC dynamic, hand-maintained                     | wgpu-native 27 (upstream: 29.0.1.1, 2026-06-23)  | 2025-12-01                          | `0.27.0` (2025-12-01)        | 971 / 174     | maintained-slow                       |
| [wgpu-d][wgpu-d]                     | wgpu-native, idiomatic wrapper                      | ImportC via a pre-generate step                     | wgpu-native 0.17 (pre-standard API)              | 2024-02-09                          | `0.3.1` (2024-02-10)         | 232 / 2       | stale                                 |
| [webgpu-headers-d][webgpu-headers-d] | `webgpu-headers` + wgpu-native `ffi/wgpu.json`      | generated by a D generator                          | current standard headers                         | 2026-10-31                          | none (not on dub)            | —             | experiment; dub license "proprietary" |
| [sokol-d][sokol-d]                   | sokol (`sokol_gfx`, app, audio, …)                  | generated by sokol's `gen_d.py`                     | sokol master by commit (`55481695…`, 2026-12-07) | 2026-12-07                          | `v0.4.8` (2026-10-23)        | 365 / 5       | active                                |
| [bindbc-bgfx][bindbc-bgfx]           | bgfx                                                | BindBC static + dynamic, generated upstream         | bgfx API 129 (upstream `bgfx.idl`: 175)          | 2025-10-10                          | `1.129.0` (2025-10-10)       | 1266 / 5      | maintained-slow, leaning stale        |
| [bindbc-sdl][bindbc-sdl]             | SDL3 including the SDL_GPU API (`source/sdl/gpu.d`) | BindBC static + dynamic                             | SDL 3.4.x (to 3.4.22)                            | 2026-12-09                          | `2.4.4` (2026-09-27)         | 107713 / 2832 | active                                |
| [Niobium][niobium]                   | D-native RHI over Metal (metal-d) and Vulkan (nuvk) | D classes, ref-counted (`nulib`)                    | Vulkan 1.3+, Metal                               | 2026-11-03 (`refactor`: 2026-12-11) | none (tag `nightly`)         | —             | active, pre-release                   |
| [gfx-d][gfx-d]                       | D-native "Graal" layer over Vulkan and GL3          | D                                                   | Vulkan 1.0-era                                   | 2021-11-25                          | `0.2.1` (2020-11-15)         | 514           | dead                                  |
| [pukan][pukan]                       | D-idiomatic Vulkan library and renderer             | D over Vulkan                                       | Vulkan                                           | 2026-12-11                          | `0.0.15` (2026-12-10)        | 91            | active; "a testing ground"            |
| [Hipreme Engine][hipreme]            | engine with a renderer abstraction                  | D over GL/GLES/WebGL, D3D11, Metal                  | Metal 2.4, D3D11, GL 3 / GLES 3/2, WebGL 1       | 2026-07-04 (master)                 | `1.1.0` (2025-07-28)         | 141           | maintained-slow                       |
| [Dagon][dagon]                       | engine on OpenGL 4.3 (SDL2, dlib)                   | bindbc-opengl                                       | OpenGL 4.3 core                                  | 2026-12-06                          | `1.9.1` (2026-11-18)         | 3068 / 21     | maintenance mode                      |
| [Dagon 2][dagon2]                    | engine on SDL_GPU (Vulkan backend only)             | bindbc-sdl, bindbc-glslang, bindbc-spirvcross       | SDL 3.4.0                                        | 2026-11-12                          | `2.0.1-alpha.7` (2026-11-12) | 65            | active                                |
| [Dawnforge][dawnforge]               | 3D engine on wgpu-native + SDL3                     | hand-written `extern(C)`; ImportC for Box3D, Recast | wgpu-native 29.0.1.1 (newest of any D project)   | 2026-12-09                          | `2.1.0` (2026-12-09)         | 10            | active, brand new                     |
| [dew][dew]                           | GUI engine: Vello 2D + wgpu 3D embeds               | over bindbc-wgpu `~>0.27.0` and `vello-d`           | wgpu-native 27                                   | —                                   | `0.1.10` (2026-12-07)        | 268 / 145     | active                                |
| [Inochi2D][inochi2d]                 | 2D puppet library, renderer-agnostic draw lists     | D (`nulib`, `numem`)                                | —                                                | 2026-11-25                          | `0.8.7` (2024-10-02)         | 14095 / 362   | active (`main` far ahead of dub)      |
| [raylib-d][raylib-d]                 | raylib (OpenGL)                                     | static, hand-maintained                             | raylib 6.2                                       | 2026-10-18                          | `6.2.0` (2026-10-19)         | 23129 / 1615  | active                                |

Platform bindings beneath them:

| Project                            | Binds                                | Style                                    | Last release                  | Status                               |
| ---------------------------------- | ------------------------------------ | ---------------------------------------- | ----------------------------- | ------------------------------------ |
| [ErupteD][erupted]                 | Vulkan                               | generated from `vk.xml`, runtime loading | `3.0.1+v1.4.366` (2026-10-26) | **revived** (see below)              |
| [nuvk][nuvk]                       | Vulkan 1.3+, `@nogc`, SPIR-V tooling | hand-written loader + wrapper            | `0.5.1` (2025-10-17)          | maintained; Niobium's Vulkan backend |
| [bindbc-vulkan][bindbc-vulkan]     | Vulkan                               | BindBC                                   | `0.0.1` (2025-07-31)          | stale                                |
| [metal-d][metal-d]                 | Metal, MetalKit, MetalFX             | hand-written `extern(Objective-C)`       | `0.5.3` (2026-06-26)          | maintained                           |
| [D-Metal-Binding][d-metal]         | Metal                                | hand-written over `objc_meta`            | `2.1.0` (2024-03-17)          | stale                                |
| `directx-d` ([dub][directx-d-dub]) | D3D9–12 COM interfaces               | hand-written                             | `0.14.1` (2022-11-15)         | stale but used (13,895 dl)           |
| ImportC on the C headers           | anything with a C header             | the D compiler                           | always current                | sparkles' route for Vulkan           |

> [!IMPORTANT]
> **Correction to the [ErupteD deep-dive][d-erupted]** (checked June 11, 2026, when it was
> stale): ErupteD released `3.0.0+v1.3.265` and `3.0.1+v1.4.366` on 2026-10-26, HEAD
> `85d020fb950aa43497cf4d7ec70b8fcd94ffd86f` (tag `v3.0.1+v1.4.366`), tracking Vulkan 1.4.366 —
> the same registry revision as the Vulkan-Docs clone this catalog cites. The dub license
> moved from BSD-2 to MIT. Verified with `git ls-remote --tags` and the registry API.

Searched for and **not found**: any D binding or wrapper of NVRHI, Diligent Engine, The Forge, NRI or LLGL (code.dlang.org searches for `nvrhi`, `diligent`, `nri`, `d3d12`, `rhi`; GitHub searches restricted to D); any maintained Dawn binding (the only Dawn-related project, `dusk`, a `dawn.json` generator, last pushed 2022-06-08); `dgpu`. `vulkanish` (helpers over ErupteD, `1.0.0-alpha.1`, 2020) and `teraflop` (last push 2024-05) are dead.

---

## How it works: the options by tier

### Cross-API layers through bindings

**WebGPU via wgpu-native.** [bindbc-wgpu][bindbc-wgpu] is the maintained route: a BindBC dynamic binding whose [`webgpu.d`][bindbc-wgpu-webgpu] already uses the standardized `webgpu-headers` API (`WGPUStringView`, `WGPUFuture`/`wgpuInstanceWaitAny`, `WGPUCallbackMode`). Its README carries the caveat "This binding may be not up to date with latest API revisions" ([README][bindbc-wgpu-readme]), and it is: two wgpu-native majors behind. Dawnforge's hand-written bindings track 29.0.1.1 but are not a reusable package. Choosing this route means [wgpu](./wgpu.md)'s tracked model — bind groups, automatic barriers, WGSL (or SPIR-V through naga) — with a Rust shared library in the process.

**sokol_gfx via sokol-d.** The only binding regenerated automatically on every upstream change ([sokol-d][sokol-d]: "Auto-generated D bindings for the sokol headers"); backends Metal, D3D11, GL/GLES, WebGL2, WebGPU, and Vulkan on Linux/Windows. It inherits [sokol_gfx](./sokol-gfx.md)'s slot-based, barrier-free model and requires frontend 2.111+.

**bgfx via bindbc-bgfx.** Generated by bgfx's own IDL tooling and copied in, but frozen at API 129 against upstream's 175; a user can regenerate. It inherits [bgfx](./bgfx.md)'s submit-ordered, view-sorted immediate model and `shaderc` shader pipeline.

**SDL_GPU via bindbc-sdl.** [bindbc-sdl][bindbc-sdl] covers the SDL3 GPU API (about 550 `SDL_*GPU*` references in `source/sdl/gpu.d`) and `SDL_shadercross`; it is the most downloaded package on this page. Dagon 2 is its proof of use: "Although SDL GPU is a multi-backend API, Dagon 2 currently targets only Vulkan backend" ([README][dagon2]). The license changed to LGPL-3.0-or-later with `2.4.4` (2026-09-27) per its dub manifest — relevant to a BSL-1.0 project. See [SDL_GPU](./sdl-gpu.md).

### D-native abstraction layers

#### Niobium

The closest thing D has to a modern RHI. [Niobium][niobium] (BSL-1.0, Luna Nielsen, Inochi2D project) is ~4,460 lines of API in `source/` with a Vulkan backend (~7,410 lines, on [nuvk][nuvk]) and a Metal backend (~4,190, on [metal-d][metal-d]), plus `niobium:nir`, an IR (~11,900 lines), and `dlslc`, a "DLSL compiler" built on the `dmd` frontend package — counted with `find <dir> -name '*.d' -print0 | xargs -0 cat | wc -l` at `781936260231690b222390897a3761de9bdc01ce`. Its shape is Metal's: a `NioCommandBuffer` produces `NioRenderCommandEncoder`/`NioTransferCommandEncoder`s with slot binding (`setFragmentTexture(NioTexture, uint slot)`, `setVertexBuffer(NioBuffer, ulong offset, uint slot)`), objects are `NuRefCounted` classes, and synchronization is Metal-4-like stage barriers — `insertBarrier(NioPipelineStage afterStages, NioPipelineStage beforeStages)` — plus fences and per-resource `memoryBarrier` ([`cmd.d`][niobium-cmd]). It is pre-release (no dub release; a `refactor` branch was rewriting the Vulkan "driver" on the survey date) and its README recommends the `redub` build tool on Linux for link-order guarantees.

#### Others

- **[gfx-d][gfx-d]** — "an abstraction layer (here named Graal - Graphics API abstraction layer)" over Vulkan and GL3 ([README][gfx-d-readme]); dead since 2021, Vulkan 1.0-era design.
- **[pukan][pukan]** — an idiomatic D Vulkan library where "Rendering features are chosen at compile time, not at startup" ([README][pukan-readme]); self-described "(It's a testing ground now)".
- **[Hipreme Engine][hipreme]** — "Abstraction over renderer and audio player guaranteeing best performance and unified API" ([README][hipreme-readme]), with backends under `modules/renderer/backends/{gl,d3d,metal}` (D3D11, Metal 2.4, GL 3, GLES 3/2, WebGL 1); no Vulkan or WebGPU.

### Engines

- **Dagon** is in maintenance mode on OpenGL 4.3: "Further development continues in Dagon 2 branch, SDL3 port of the engine with Vulkan-based rendering" ([README][dagon-readme]). Dagon 2 compiles GLSL 4.60 to SPIR-V with bindbc-glslang.
- **Dawnforge** (2026-12-09, `2.1.0`) is a WebGPU engine: "Dawnforge is a 3D game engine written in D, built on WebGPU (wgpu-native) and SDL3" ([README][dawnforge-readme]).
- **Inochi2D** moved its renderer out: the library is now "A bring-your-own-renderer realtime 2D puppet library" ([`dub.sdl`][inochi2d-dub]) that emits draw lists (`inochi2d.core.render.drawlist`); official apps render through Niobium. The dub release (`0.8.7`, 2024) predates this.

### The shader side

No D-native RHI ships a shader language that compiles D to SPIR-V for graphics stages. Dagon 2 uses GLSL; Niobium has its own `dlslc` (a D-hosted shader compiler, IR not documented in its README); sokol-d and bindbc-bgfx inherit `sokol-shdc` and `shaderc`. Upstream LDC's dcompute targets OpenCL SPIR-V and CUDA only; the Vulkan target, [ldc-developers/ldc#5132][ldc-5132] ("Init vulkan"), was still **open** on 2026-12-11 (created 2026-05-24, last updated 2026-09-10), and `libmir/dcompute` last committed on 2026-11-02 (`ef9d13f60da488f6f44401ffe03832f2b4046a0d`, release `0.1.1` from 2025-06-12). Sparkles' fork adds a fragment stage and vertex stage on top; see [dcompute and `sparkles:shaders`][dcompute]. Sparkles is therefore the only D project compiling D itself into Vulkan graphics shaders.

---

## Comparison along the spine

For the three options that could plausibly carry sparkles' renderer: bindbc-wgpu (a tracked RHI), sokol-d (an immediate-style layer), and Niobium (a D-native thin layer). Raw Vulkan through ImportC — what sparkles has — is the reference column; see [the baseline](./sparkles-baseline.md).

| Dimension                         | bindbc-wgpu (wgpu)                                                          | sokol-d (sokol_gfx)                                     | Niobium                                              | sparkles today (ImportC Vulkan)                          |
| --------------------------------- | --------------------------------------------------------------------------- | ------------------------------------------------------- | ---------------------------------------------------- | -------------------------------------------------------- |
| Resources and memory              | buffers/textures; `mapAsync`; no pointers                                   | immutable/dynamic/stream buffers and images; no mapping | buffers, textures, heaps                             | sub-allocator + frame arena, persistent mapping          |
| Binding model                     | bind groups + layouts                                                       | numbered slots per stage                                | Metal-style numbered slots per stage                 | descriptor sets, 3 images + 2 samplers                   |
| Pipelines and shaders             | WGSL or SPIR-V via naga                                                     | `sokol-shdc` (GLSL in, per-backend out)                 | `dlslc` / NIR                                        | D → SPIR-V (dcompute fork), GLSL for raylib              |
| Synchronization                   | automatic                                                                   | none exposed                                            | stage barriers, fences, per-resource memory barriers | explicit sync1 image barriers                            |
| Commands and submission           | encoders, one queue                                                         | immediate passes, `sg_commit`                           | command buffers + encoders                           | per-slot command buffers, one queue                      |
| Presentation and device lifecycle | `wgpu` surface; device-lost callback                                        | owns the swapchain through `sokol_app`/glue             | `NioSurface`/drawables                               | `vulkan-wsi` swapchain, host-owned, device-loss recovery |
| Portability                       | Vulkan, Metal, D3D12, GL; web                                               | Metal, D3D11, GL/GLES, WebGL2, WebGPU, Vulkan           | Vulkan, Metal                                        | Vulkan (+ MoltenVK)                                      |
| Tooling and validation            | wgpu's validation; RenderDoc via backends                                   | sokol's validation layer in debug builds                | backend layers                                       | Khronos validation in every readback test                |
| Overhead                          | tracking cost on every call                                                 | low per call                                            | ref-counting on every object                         | no tracking, no ref-counting                             |
| API surface and ergonomics        | ~2.7k lines of hand-maintained D; Rust `.so` at run time; two majors behind | regenerated each upstream commit; C ABI                 | idiomatic D classes, GC-free `nulib`; unreleased     | raw Vulkan with D ergonomics                             |

The three diverge from sparkles' constraints in the same place: each owns a shader toolchain sparkles does not use, and each (sokol most of all) assumes it owns more of the frame than the [host/renderer seam](./sparkles-baseline.md#what-a-sparkles-rhi-must-keep) allows.

## Strengths

- Every mainstream cross-API layer except NVRHI/Diligent/The Forge/NRI/LLGL has a D binding, and two (sokol-d, bindbc-sdl) are regenerated or updated within days of upstream.
- The D-specific tooling is strong where it exists: BindBC's `@nogc`/BetterC conventions, `extern(Objective-C)` making a hand-written Metal binding (metal-d) practical, and ImportC making any C header current.
- Niobium shows a D-native, Metal-4-shaped layer over Vulkan and Metal is feasible in ~16k lines including both backends.
- ErupteD's October 2026 revival restores a generated, current Vulkan binding beside ImportC.

## Weaknesses

- No D option offers a bindless, pointer-based ([NGA-style](./no-graphics-api/)) model; the closest (Niobium) is slot-based.
- Bindings lag their upstreams: bindbc-wgpu by two wgpu-native majors, bindbc-bgfx by 46 bgfx API revisions.
- The D-native layers are single-maintainer and either dead (gfx-d), pre-release (Niobium), or experimental (pukan).
- Licensing shifts (bindbc-sdl to LGPL-3.0-or-later; webgpu-headers-d "proprietary") need checking before adoption.
- None integrates with a D→SPIR-V shader compiler; adopting any of them means a second shader language beside `sparkles:shaders`.

## Key design decisions and trade-offs

The decisions here are the ones open to sparkles.

| Decision                                               | Rationale                                                                | Trade-off                                                                                    |
| ------------------------------------------------------ | ------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------- |
| Adopt bindbc-wgpu (wgpu-native)                        | the broadest backend coverage, the web, a maintained Rust implementation | Rust shared library dependency; tracked model; WGSL/naga instead of D shaders; lags upstream |
| Adopt sokol-d                                          | always current, tiny C core, D3D11/GL/Metal/WebGPU                       | owns the swapchain and frame; slot model; no compute-first or bindless path; `sokol-shdc`    |
| Adopt bindbc-sdl's SDL_GPU                             | maintained, widely used, multi-backend                                   | SDL owns windows and swapchains — collides with `sparkles:wsi`; LGPL from 2.4.4              |
| Contribute to / depend on Niobium                      | D-native, Metal-4-shaped barriers, Vulkan + Metal                        | pre-release, single maintainer, `redub` build, ref-counted classes, own shader compiler      |
| Write a sparkles RHI over ImportC Vulkan (status quo+) | headers always current; fits scopes, device-loss recovery and D shaders  | every abstraction written in-house; other native backends (Metal, D3D12) also in-house       |

## Relevance to sparkles

- **Nothing in the D ecosystem can replace the sparkles stack without giving up a constraint it holds**: the host-owned frame loop on `sparkles:wsi`, device-loss recovery as a scope ending, D shaders compiled by the pinned `shader-compile`, and the Vulkan 1.1 Android floor.
- **Borrow, don't adopt.** Niobium's stage-only barrier signature and encoder split are a D-idiomatic precedent for a Metal-4/NGA-style sparkles API; metal-d is the route if sparkles ever wants a native Metal backend beside MoltenVK/KosmicKrisp; ErupteD's revival is worth tracking as a generated alternative to ImportC for typed `pNext` chains.
- **The shader compiler is the moat.** Sparkles' dcompute fork is the only D→SPIR-V graphics path; an RHI decision should be made around what that compiler can emit (see [native APIs](./native-apis.md#relevance-to-sparkles)).

## Sources

- Bindings and layers: [bindbc-wgpu][bindbc-wgpu] ([README][bindbc-wgpu-readme], [`webgpu.d`][bindbc-wgpu-webgpu]), [wgpu-d][wgpu-d], [webgpu-headers-d][webgpu-headers-d], [sokol-d][sokol-d], [bindbc-bgfx][bindbc-bgfx] ([README][bgfx-readme]), [bindbc-sdl][bindbc-sdl], [raylib-d][raylib-d].
- D-native layers and engines: [Niobium][niobium] ([README][niobium-readme], [`cmd.d`][niobium-cmd]), [gfx-d][gfx-d] ([README][gfx-d-readme]), [pukan][pukan] ([README][pukan-readme]), [Hipreme Engine][hipreme] ([README][hipreme-readme]), [Dagon][dagon] ([README][dagon-readme]), [Dagon 2][dagon2], [Dawnforge][dawnforge] ([README][dawnforge-readme]), [dew][dew], [Inochi2D][inochi2d] ([`dub.sdl`][inochi2d-dub]).
- Platform bindings: [ErupteD][erupted], [nuvk][nuvk], [bindbc-vulkan][bindbc-vulkan], [metal-d][metal-d], [D-Metal-Binding][d-metal], [`directx-d`][directx-d-dub].
- Shader side: [ldc-developers/ldc#5132][ldc-5132], [libmir/dcompute][libmir-dcompute], [dcompute and `sparkles:shaders`][dcompute].
- Registry: [code.dlang.org][dub-registry]; loader convention: [bindbc-loader][bindbc-loader].
- Related: [ErupteD and the D landscape][d-erupted], [sparkles baseline](./sparkles-baseline.md), [concepts](./concepts.md).

<!-- References -->

[tiers]: ./concepts.md#abstraction-tiers
[d-erupted]: ../vulkan/d-erupted.md
[dcompute]: ../shading-languages/dcompute.md
[dub-registry]: https://code.dlang.org/
[directx-d-dub]: https://code.dlang.org/packages/directx-d
[bindbc-loader]: https://github.com/BindBC/bindbc-loader
[bindbc-wgpu]: https://github.com/DLangGamedev/bindbc-wgpu/tree/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44
[bindbc-wgpu-readme]: https://github.com/DLangGamedev/bindbc-wgpu/blob/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44/README.md
[bindbc-wgpu-webgpu]: https://github.com/DLangGamedev/bindbc-wgpu/blob/1edd4f582bbcaa87cd4bca9fc70e8da70c45fd44/src/bindbc/wgpu/c/webgpu.d
[wgpu-d]: https://github.com/chances/wgpu-d/tree/a61abd009aba5045e370e13d2810a16dd1fd38b1
[webgpu-headers-d]: https://github.com/QuantumSegfault/webgpu-headers-d/tree/5543607a07a5133bea81de3719c86d88972b808f
[sokol-d]: https://github.com/floooh/sokol-d/tree/3c3fae390eebaa6c9cf4f69d9eddd17605f37086
[bindbc-bgfx]: https://github.com/BindBC/bindbc-bgfx/tree/5964d398bfb65268871e2ea9b1c0cb23ac5dd0dc
[bgfx-readme]: https://github.com/BindBC/bindbc-bgfx/blob/5964d398bfb65268871e2ea9b1c0cb23ac5dd0dc/README.md
[bindbc-sdl]: https://github.com/BindBC/bindbc-sdl/tree/969c2b08a49aac58f8417ce6b168708bde2802f9
[niobium]: https://github.com/Inochi2D/niobium/tree/781936260231690b222390897a3761de9bdc01ce
[niobium-readme]: https://github.com/Inochi2D/niobium/blob/781936260231690b222390897a3761de9bdc01ce/README.md
[niobium-cmd]: https://github.com/Inochi2D/niobium/blob/781936260231690b222390897a3761de9bdc01ce/source/niobium/cmd.d
[gfx-d]: https://github.com/rtbo/gfx-d/tree/72a87e721620506e813c4292beb61afac8465b79
[gfx-d-readme]: https://github.com/rtbo/gfx-d/blob/72a87e721620506e813c4292beb61afac8465b79/README.md
[pukan]: https://github.com/denizzzka/pukan/tree/ff53460ee14a077c6290ad6eb61bca2865d9e95c
[pukan-readme]: https://github.com/denizzzka/pukan/blob/ff53460ee14a077c6290ad6eb61bca2865d9e95c/README.md
[hipreme]: https://github.com/MrcSnm/HipremeEngine/tree/c092eebef8ed1a0e75e636306a725a4caacc8118
[hipreme-readme]: https://github.com/MrcSnm/HipremeEngine/blob/c092eebef8ed1a0e75e636306a725a4caacc8118/README.md
[dagon]: https://github.com/gecko0307/dagon/tree/868f6a05e0c100a716e4991fe75527148c1ded20
[dagon-readme]: https://github.com/gecko0307/dagon/blob/868f6a05e0c100a716e4991fe75527148c1ded20/README.md
[dagon2]: https://github.com/gecko0307/dagon2/tree/6d60898de5476f42b40f215c1a6b40795c354000
[dawnforge]: https://github.com/leotada/dawnforge/tree/2af84831ec7ff2d1fb9d9e84b105bb800b8692d2
[dawnforge-readme]: https://github.com/leotada/dawnforge/blob/2af84831ec7ff2d1fb9d9e84b105bb800b8692d2/README.md
[dew]: https://github.com/dlang-supplemental/dew/tree/a223aaa201b2bc744be512c5fdd3050aecb03ab3
[inochi2d]: https://github.com/Inochi2D/inochi2d/tree/08aa172c65b2f908aa8393301ce6fa85415da4d7
[inochi2d-dub]: https://github.com/Inochi2D/inochi2d/blob/08aa172c65b2f908aa8393301ce6fa85415da4d7/dub.sdl
[raylib-d]: https://github.com/schveiguy/raylib-d/tree/b0ad1d65981f15b918db651ec2ca4f2693e03a93
[erupted]: https://github.com/ParticlePeter/ErupteD/tree/85d020fb950aa43497cf4d7ec70b8fcd94ffd86f
[nuvk]: https://github.com/Inochi2D/nuvk/tree/f13d5977c79f95ff7c0673c6013649595375035d
[bindbc-vulkan]: https://github.com/DLangGamedev/bindbc-vulkan/tree/baf064f0927f6a30df5e05007d897452b07a8e03
[metal-d]: https://github.com/Inochi2D/metal-d/tree/c38698452b48985b7755746b4a24e011c0ff1ec5
[d-metal]: https://github.com/MrcSnm/D-Metal-Binding/tree/f1dcdf9f17d6f7985330120ef4bee377a3f2ae48
[ldc-5132]: https://github.com/ldc-developers/ldc/pull/5132
[libmir-dcompute]: https://github.com/libmir/dcompute/tree/ef9d13f60da488f6f44401ffe03832f2b4046a0d
