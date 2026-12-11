# Unreal Engine RHI (C++)

The most widely shipped engine RHI: a thin, immediate-mode command-list layer over D3D12, Vulkan,
Metal, D3D11 and OpenGL ES, with a render graph (RDG) on top that owns barriers and transient memory,
and a PSO precaching system that exists because the API's pipeline model met a material system
that produces permutations by the thousand.

| Field             | Value                                                                                                                                                                                                                        |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C++ (engine source); HLSL (`.usf`/`.ush`) for shaders                                                                                                                                                                        |
| License           | Unreal Engine EULA (source-available to registered users; not open source)                                                                                                                                                   |
| Repository        | `EpicGames/UnrealEngine` on GitHub — access gated behind the EULA; **not consulted for this page**                                                                                                                           |
| Documentation     | [Graphics programming overview][gfx-overview] · [Parallel rendering overview][parallel] · [Render Dependency Graph][rdg] · [Mesh drawing pipeline][mdp] · [PSO precaching][pso-precache] · [Bundled PSO caches][pso-bundled] |
| Key authors       | Epic Games rendering and RHI teams; the PSO precaching post is by Kenzo ter Elst, Daniele Vettorel, Allan Bentham and Mihnea Balta ([80.lv report][80lv])                                                                    |
| Category          | `engine RHI` ([tiers][c-tiers])                                                                                                                                                                                              |
| Backends          | D3D12, D3D11, Vulkan, Metal, OpenGL ES, plus console RHIs and a null RHI ([command-line reference][cmdline])                                                                                                                 |
| Hardware floor    | Feature levels `ES3_1`, `SM5`, `SM6`; Nanite/VSM need D3D12 with SM 6.6 atomics or Vulkan with `VK_KHR_shader_atomic_int64` ([specifications][hw-specs])                                                                     |
| Revision surveyed | Not applicable — no source checkout. Documentation read December 11, 2026 (the live pages are labelled "Unreal Engine 5.9 Documentation"; the 5.5 release notes are the newest notes that rendered for us)                   |

> [!IMPORTANT]
> **Surveyed from public documentation only.** Unreal's source is behind an EULA-gated GitHub
> organisation and was deliberately not accessed. Every claim below is tied to a page on
> `dev.epicgames.com`, an Epic release note, an Epic forum post, or press coverage of an Epic blog
> post, and each is marked where the source is secondary or community-written. There are no
> line counts, no verbatim code excerpts and no SHA pins on this page for that reason; the code
> block in [How it works](#how-it-works) is a schematic, not a quotation. Several pages, notably
> the API reference, render client-side and could not be read; facts only seen in search-indexed
> snippets of them are marked _(API reference, search snippet)_.

---

## Overview

### What it solves

Unreal runs one renderer — deferred and forward desktop paths, the mobile renderer, Nanite, Lumen,
ray tracing — on every platform Epic ships to. The RHI is the seam that keeps that renderer
platform-independent: it is the layer the renderer writes `FRHICommandList` commands against, and
each platform supplies a context that translates them. Three later systems were built on and
around that seam as the APIs underneath it moved from D3D11 to D3D12/Vulkan/Metal:

1. **A deferred command list and an RHI thread** ([parallel rendering][parallel]), so the cost of
   driving an explicit API moves off the render thread and can be spread over worker threads.
2. **The Render Dependency Graph** ([RDG][rdg]), so barriers, async-compute fences and transient
   memory are derived from declared pass inputs instead of written by hand.
3. **PSO precaching** ([PSO precaching][pso-precache]), so the pipeline objects that D3D12 and
   Vulkan require are compiled before a draw needs them.

The third is the one [No Graphics API][nga] (NGA) names as its motivation: _"The PSO permutation
explosion is the biggest problem we need to solve."_ Unreal is the clearest production record of
what that problem costs an engine that cannot change the API.

### Design philosophy

The RHI's stated goal, from the [graphics programming overview][gfx-overview]:

> _"The RHI is a thin layer above the platform specific graphics API."_

and its approach to hardware variance:

> _"Feature sets are quantized into ERHIFeatureLevel to keep the complexity low."_

Above it, RDG is the layer engine code is meant to target ([RDG][rdg]):

> _"All high-level rendering code should be written using RDG, especially if any of the advanced
> features listed above are required."_

The two together are a split NGA's blog describes from the outside: DX12/Vulkan's
ahead-of-time persistent objects met engine RHIs built for immediate-mode APIs, and engines
grew a _"low-level graphics remapping layer"_ to bridge them ([NGA][nga], section _Low-level
graphics APIs change the industry_). Unreal's RHI is that remapping layer; RDG is the part of it
that reasons about a whole frame.

---

## How it works

**Threads.** The [parallel rendering overview][parallel] describes three timelines. The game thread
runs a frame ahead of the render thread (_"Unreal Engine 4 is normally configured as a "single
frame behind" renderer."_). The render thread is now a front end that builds platform-agnostic
command lists, and _"a new thread, the RHI Thread, translates (executes) them via the appropriate
graphics API on the backend."_ Commands are structs derived from an `FRHICommand` template whose
`Execute` runs at translation; each platform supplies an `IRHICommandContext` that does
state-shadowing, validation and the API calls. Submission order to the GPU is kept identical to
what a single-threaded renderer would produce.

**Parallel translation.** Command lists recorded in parallel on the front end are translated in
parallel on the back end: _"This separation enables independent backend parallelization on
platforms that support it"_ — the page names consoles, DX12 and Vulkan ([parallel][parallel]). The
switches are `r.rhicmdusedeferredcontexts` and `r.rhicmduseparallelalgorithms` (both default 1),
`r.rhithread.enable` (0 translates on the render thread), and `r.rhicmdbypass` (render thread
calls the RHI directly, only without an RHI thread). Epic staff state that _"In 5.4, the RHI was
parallelized to improve scalability as well"_ ([forum, Epic staff][forum-rhi-changes]), and the
5.5 notes credit parallel-translation work with a _"dramatic performance increase of up to 2x"_
in some cases ([5.5 release notes][ue55]).

**The graph.** A frame's high-level rendering is recorded into an `FRDGBuilder`: create resources,
`AddPass` with a parameter struct, `ERDGPassFlags` and a lambda, then `Execute`. _"All RHI commands
are deferred into pass lambdas, which are called on the execute timeline."_ ([RDG][rdg]). The
pass's `BEGIN_SHADER_PARAMETER_STRUCT` is both the shader's parameter block and the graph's
dependency declaration. A schematic built from the identifiers the RDG page documents (not copied
from the engine; the page's own examples are longer):

```cpp
// Schematic only — identifiers from the RDG documentation, not engine source.
BEGIN_SHADER_PARAMETER_STRUCT(FBlurParameters, )
    SHADER_PARAMETER_RDG_TEXTURE(Texture2D, Input)        // read  → SRV transition
    SHADER_PARAMETER_RDG_TEXTURE_UAV(RWTexture2D, Output) // write → UAV transition
END_SHADER_PARAMETER_STRUCT()

FRDGTextureRef Output = GraphBuilder.CreateTexture(Desc, TEXT("Blur.Output")); // transient
auto* Params = GraphBuilder.AllocParameters<FBlurParameters>();
Params->Input  = Input;
Params->Output = GraphBuilder.CreateUAV(Output);

GraphBuilder.AddPass(RDG_EVENT_NAME("Blur"), Params, ERDGPassFlags::Compute,
    [Params, Shader](FRHIComputeCommandList& RHICmdList)
    {
        FComputeShaderUtils::Dispatch(RHICmdList, Shader, *Params, GroupCount);
    });

GraphBuilder.QueueTextureExtraction(Output, &PooledOutput); // outlive the graph
GraphBuilder.Execute();
```

**Draws.** Mesh rendering does not go through RDG pass-by-pass but through cached
`FMeshDrawCommand`s. A pass-specific `FMeshPassProcessor` turns an `FMeshBatch` into a command
that _"is a fully stateless draw description that stores everything that the RHI needs to know
about a mesh draw"_ — shaders, bindings, draw parameters, pipeline state ([mesh drawing
pipeline][mdp]). Static meshes build theirs once and reuse them until the proxy leaves the scene;
merging (dynamic instancing) happens just above the RHI when bindings match.

**Header layout.** Not measured. The documented module names are `RHI` (types such as
`ERHIAccess`, `FRHITransitionInfo`, `ERHIBindlessConfiguration`), `RenderCore` (shader parameter
metadata, `ShaderParameterMacros.h`, `FRDGBuilder`), per-API modules (`D3D12RHI`, `VulkanRHI`,
…) and `NullDrv` (`FNullDynamicRHI`) ([RHI API index][api-rhi]; [`FShaderParametersMetadata`][api-spm]).

---

## Resources and memory

The RHI is a **resource-object** API: textures, buffers, views and uniform buffers are RHI objects,
not addresses. The documentation exposes no GPU pointer or buffer-device-address concept to engine
code ([GPU pointers][c-gpu-pointers] are absent from every page surveyed).

**Transient memory is the graph's.** RDG resources are either _transient_ (lifetime bounded by the
graph, memory may alias) or _external_ (registered from or extracted to a pooled resource). The
transient allocator places resources on the execution timeline: _"Resources with disjoint lifetimes
may overlap in memory."_ ([RDG][rdg]). `r.RDG.TransientAllocator` toggles it; off, RDG falls back to
the render-target pool. `RegisterExternalTexture`/`RegisterExternalBuffer` bring pooled resources in,
`QueueTextureExtraction` hands a result out after `Execute`, and `ConvertToExternal` allocates
immediately. Resource pointers are graph-owned: _"RDG resource pointers are owned by the Graph
Builder. They become invalid after it is destroyed."_

**Uploads.** The parallel rendering page notes that buffer `Lock`/`Unlock` bypass the command list
and are issued from the render thread, with the RHI thread flushed or the data copied and queued
depending on platform ([parallel][parallel]). No ReBAR- or UMA-specific upload path is documented
for engine code ([upload paths][c-upload]); whether D3D12's `GPU_UPLOAD` heap is used internally is
**not verifiable** from public material.

**Scene data.** Per-primitive data lives in **GPU Scene**, a scene-wide buffer indexed by
`PrimitiveId` and read with `GetPrimitiveData()` rather than a per-primitive uniform buffer
([mesh drawing pipeline][mdp]) — engine-level bindless data in the [NGA][nga] sense, built on
ordinary structured buffers.

## Binding model

**Uniform buffers and parameter structs.** Shader parameters are C++ structs declared with
macros. `FShaderParametersMetadata` classifies them as a `UniformBuffer` (compile-time),
a `DataDrivenUniformBuffer` (generated from assets such as material parameter collections or
Niagara), or a `ShaderParameterStruct` (render-pass and shader parameters)
([`EUseCase`][api-usecase], API reference, search snippet). One struct serves three roles: the
shader's constant layout, the RHI binding list (`FShaderParameterBindings` stores each parameter's
offset and size, [API reference][api-bindings], search snippet), and — inside RDG — the dependency
declaration. _"RDG uniform buffers must be declared using SHADER_PARAMETER_RDG_UNIFORM_BUFFER"_
([RDG][rdg]).

**Frequency.** The [mesh drawing pipeline][mdp] groups parameters by update frequency — pass,
vertex factory, material instance, lightmap, primitive — and puts pass- and material-level data in
shared uniform buffers _because_ per-draw differences defeat merging: _"Note that setting different
bindings per-draw prevents draw call merging."_ That is the [binding-models][c-binding] problem
NGA's single root pointer is aimed at, solved here by convention above a slot model.

**Bindless, opt-in and staged.** Bindless is a per-shader-platform configuration, not a different
API. `ERHIBindlessConfiguration` has the levels `Disabled`, `RayTracing`, `Minimal`, `All`, and
_"Each value should include more shaders than the previous"_ (API reference, search snippet
[`ERHIBindlessConfiguration`][api-bindless]). `FRHIDescriptorRangeDesc` manages ranges of the
platform's bindless descriptor heap whose offset a shader can read ([API reference][api-range],
search snippet) — the same contiguous-range idea NGA proposes in place of descriptor tables. The
5.5 release notes say _"the number of platforms which can use Bindless Resources has been
increased"_ and that bindless _"is also a requirement for full ray tracing support on Vulkan"_
([5.5 release notes][ue55]). How it is switched on is documented only by users: in 5.4,
`rhi.Bindless.Resources=Enabled` / `rhi.Bindless.Samplers=Enabled`, or
`BindlessConfiguration=All` under `[ShaderPlatformConfig PCD3D_SM6]`, with one poster reading
`BaseWindowsEngine.ini` as enabling it by default only on Mac ([forum, 5.4][forum-bindless]); in
5.5 on Linux the Vulkan RHI asserts _"Vulkan ray tracing pipelines are only supported in
bindless."_ and logs that bindless _"must currently be fully enabled (all samplers and resources)
or fully disabled"_ ([forum, 5.5][forum-vk-rt]). See [bindless and descriptor heaps][c-bindless].

> [!NOTE]
> The rollout pattern is the finding: an engine with a slot-based binding model added bindless
> incrementally, per platform and per shader class, with ray tracing as the forcing function
> (an Epic staffer in a D3D12 thread says the team is _"looking into removing non-bindless path
> for HWRT"_, [forum][forum-d3d12-bindless]). No public page states that bindless is the default
> on D3D12 or Vulkan as of December 2026; treat the current default as **unverified**.

## Pipelines and shaders

**PSOs.** Graphics PSOs combine the shaders of a draw with fixed-function state (depth/stencil,
blend, rasterizer, render target formats); the mesh pass processor picks the state per pass
([mesh drawing pipeline][mdp]). The RHI predates PSOs — the overview still documents grouped
state setters such as `RHISetDepthState`, `RHISetBlendState` and `RHISetRasterizerState`
([overview][gfx-overview]) — and D3D11 and OpenGL ES do not have PSOs at all (_"OpenGL ES uses
program objects"_, paraphrased from [bundled PSO caches][pso-bundled]).

**The explosion.** Materials compile one shader per material × vertex factory × pass × static
switch combination, and a component _"might need a lot of PSOs to render correctly in all the
different passes."_ ([PSO precaching][pso-precache]). Epic's account of stutter, as reported by
[80.lv][80lv]: shaders ship as bytecode the driver must compile to machine code, and if that
happens just before the draw, rendering waits on the driver. See
[PSO explosion][c-pso].

**Two caches, two eras.**

| Mechanism                               | How it finds PSOs                                                                                    | Status                                                                                                                                                                             |
| --------------------------------------- | ---------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Bundled PSO cache ([docs][pso-bundled]) | Record play sessions with `-logPSO`, expand with `ShaderPipelineCacheTools` into a per-RHI `.spc`    | Recommended before 5.2 ([80.lv][80lv]). Per API: _"the cache collected with a game running with D3D12 RHI is not usable for the same game running on Vulkan."_ No ray-tracing PSOs |
| PSO precaching ([docs][pso-precache])   | On component `PostLoad`, enumerate every mesh pass the component can draw in; compile asynchronously | Recommended from 5.2 ([80.lv][80lv]); mobile gained _"Runtime automatic PSO precaching"_ in 5.5 ([5.5 notes][ue55])                                                                |

Precaching's contract is stated plainly: _"PSO Precaching performs automatic PSO collection and
async compilation for all PSOs that could be used during rendering."_ What happens on a miss is a
policy, not a stall by default: `r.PSOPrecache.ProxyCreationWhenPSOReady` delays the primitive's
proxy until its PSOs are ready, and `r.PSOPrecache.ProxyCreationDelayStrategy` either skips the draw
(0) or substitutes the default material (1). Compiled PSOs are then **discarded** to save memory and
recovered from the driver's cache — with the warning that _"Creating PSOs from the driver cache can
be slow on certain Independent Hardware Vendors (IHVs)."_ `stat PSOPrecache` reports Missed, Hit and
Too late counts; a runtime compile over `r.PSO.RuntimeCreationHitchThreshold` (20 ms) is flagged
([PSO precaching][pso-precache]). Global shaders cannot all be precached ([80.lv][80lv]).

**Shaders.** HLSL (`.usf`/`.ush`) cross-compiled per shader platform; the platforms are named by
API and feature level (`PCD3D_SM6`, `VULKAN_SM6`, `METAL_SM5`-style entries appear in the config
quoted in the forum threads above). The cross-compilation chain (DXC, SPIR-V, Metal) is **not
described** on the pages surveyed. See [shader cross-compilation][c-xc].

## Synchronization

**Below RDG: explicit transitions.** The RHI exposes state transitions: `FRHITransitionInfo`
(texture, buffer, UAV or acceleration structure plus an access state), and `FRHITransition`, _"an
opaque data structure used to represent a pending resource transition"_ ([API reference][api-transition],
search snippet). The access enum `ERHIAccess` carries states its reference describes as kept for
compatibility with the legacy `RHITransitionResources` API ([API reference][api-access], search
snippet; the 4.26 reference still documents `IRHIComputeContext::RHITransitionResources`). This is a
[resource-list barrier][c-barriers] model with D3D12-style before/after states.

**RDG: derived barriers.** Graph code declares access; RDG does the rest — _"Transitioning of
sub-resources using split-barriers to hide latency and improve overlap on the GPU."_ ([RDG][rdg]).
Copy passes without a shader declare access with `RDG_TEXTURE_ACCESS(Output, ERHIAccess::CopyDest)`.
Unused passes and resources are culled (`r.RDG.CullPasses`), adjacent raster passes merged
(`r.RDG.MergeRenderPasses`). See [render graphs][c-render-graphs] and [automatic state
tracking][c-auto].

**Async compute.** `ERDGPassFlags::AsyncCompute` with an `FRHIComputeCommandList` lambda; RDG
inserts the cross-queue fences, and _"Platforms which do not support asynchronous compute fall back
to the graphics pipe."_ (`r.RDG.AsyncCompute`, on by default) ([RDG][rdg]).

**CPU/GPU.** `FFrameEndSync` and `RHIThreadFence` on `FRHICommandListImmediate` arbitrate how far the
game, render and RHI threads may run ahead ([parallel][parallel]). Whether the D3D12/Vulkan back ends
use [timeline semaphores][c-timeline] is **not documented**.

## Commands and submission

- **Command lists are transient and recorded in parallel.** `FRHICommandList` is a recorded stream;
  `FRHICommandListImmediate` is the render thread's list, and using it inside an RDG pass removes
  that pass from parallel execution ([RDG][rdg]). `r.RDG.ParallelExecute` turns parallel pass
  recording off ([RDG][rdg]); 5.5 made RDG's execute tasks asynchronous, saving _"roughly 0.4ms"_ of
  render-thread time (paraphrase with quoted figure, [5.5 notes][ue55]).
- **Render passes are explicit and carry load actions.** _"RDG exposes fixed-function render targets
  for raster passes through the RENDER_TARGET_BINDING_SLOTS parameter."_ and _"Binding a color or
  depth/stencil target requires specifying one or more Load Actions."_ (`ERenderTargetLoadAction`,
  e.g. `ENoAction`) ([RDG][rdg]) — the [tile-based GPU][c-tbdr] contract surfaced in the graph.
- **Draws are pre-built.** Cached `FMeshDrawCommand`s, sorted and merged above the RHI; inline storage
  for 2 shader frequencies, 10 bindings and 4 vertex streams before heap allocation ([mesh drawing
  pipeline][mdp]).
- **GPU-driven work** (Nanite's culling and rasterisation, GPU Scene) lives in the renderer, built
  from compute and indirect draws; no RHI-level description of indirect commands, work graphs or
  execute-indirect signatures was found in the public pages.
- **Explicit submission hint:** `FRHISubmitCommandsHint` lets code force submission; timing otherwise
  varies by platform ([parallel][parallel]).

## Presentation and device lifecycle

**Device loss terminates.** _"When a GPU crash is detected, the engine will terminate and display a
dialog such as this:"_ ([GPU crash guide][gpu-crash]). There is no documented recovery path for
engine code; the effort goes into diagnosis instead — RHI breadcrumbs (`-gpubreadcrumbs`, on by
default in Debug/Development), D3D12 DRED (lightweight or full: _"Full mode provides more
information but has a significantly larger performance impact on the GPU."_), and NVIDIA Aftermath
(_"Aftermath doesn't have a performance cost and is always enabled on supported GPUs."_), all
switched together by `-gpucrashdebugging`. Community threads report crash dumps that do not get
written in cooked builds ([forum][forum-aftermath]). See [device loss][c-device-loss].

**Headless.** `-nullrhi`: _"Use null rendering hardware interface to run UE headless."_; there is
also `-RenderOffScreen` ([command-line reference][cmdline]). The null RHI draws nothing, so it serves
servers and commandlets, not headless rendering tests.

**Swapchain and pacing** are per-platform viewport code; the public pages describe no
RHI-level swapchain abstraction beyond the frame-ahead rules above.

## Portability and hardware floor

- **Feature levels** quantise capability: `ES3_1` (_"features of OpenGL ES3.1, Vulkan, and Metal"_),
  `SM5`, `SM6` ([overview][gfx-overview]; SM6 from the [command-line reference][cmdline]). A
  platform that cannot meet a level drops to a lower one.
- **Desktop recommendation:** _"Although some features have a minimum requirement of DirectX 11, we
  recommend DirectX 12 for most games."_ Nanite and virtual shadow maps need SM 6.6 atomics on D3D12
  or `VK_KHR_shader_atomic_int64` on Vulkan; Lumen's hardware path lists AMD RX 6000, Intel Arc
  A-series and NVIDIA RTX 2000 or newer ([specifications][hw-specs]). Those vendor floors match the
  ones NGA's summary gives for its own minimum spec (Turing, RDNA2, Alchemist) — see
  [hardware baseline][c-baseline].
- **macOS SM6** requires macOS 15 and was Beta in 5.5 ([5.5 notes][ue55]).
- **Mobile/TBDR:** the mobile renderer targets `ES3_1` on Vulkan, Metal and GL ES; render-target load
  actions are mandatory in RDG (above). The public pages do not discuss subpasses or framebuffer
  fetch at the RHI level.
- **Software rasterisers:** none documented (WARP, lavapipe and SwiftShader are not mentioned).
- **Vulkan parity:** _"Vulkan Ray Tracing features are now at parity with DX12, including on the
  Linux platform."_ ([5.5 notes][ue55]).

## Tooling and validation

- **RHI validation:** `-RHIValidation` _"Enable RHI validation."_ ([command-line reference][cmdline]);
  RHI validation logs catch improper transitions ([RDG][rdg]).
- **RDG validation** is on in Debug and Development and compiled out of Test and Shipping; RDG
  Immediate Mode (`r.RDG.ImmediateMode`, `-rdgimmediate`) _"is a debug feature which bypasses graph
  compilation"_, and _"All graph optimizations are disabled when in Immediate Mode, including
  transient allocation, graph culling, render pass merging, and so on."_ ([RDG][rdg]).
- **Transition logging** (`-rdgtransitionlog`, `r.RDG.Debug.ResourceFilter`) and **RDG Insights**
  (`-trace=rdg,defaults`), a viewer for resource lifetimes, async-compute fences, culling, pass
  merging and transient memory layout ([RDG][rdg]).
- **Debugging aids** for single-threaded reproduction: `-onethread`, `-norhithread`
  ([command-line reference][cmdline]).
- GPU crash tooling as in [device lifecycle](#presentation-and-device-lifecycle); an Unreal Fest 2023
  talk covers the breadcrumb "GPU callstack" ([forum listing][forum-crash-talk]).

## Overhead

- Parallel translation improvements: _"up to 2x"_ in some cases (5.5, [notes][ue55]); Epic keeps no
  feature-by-feature performance data for RHI or RDG changes ([forum, Epic staff][forum-rhi-changes]).
- Static draw caching: the (UE4-era) overview reports cached static draw lists _"about 3x faster on
  the rendering thread for Static Meshes"_ ([overview][gfx-overview]); the UE5 successor is the
  cached `FMeshDrawCommand`, with no published figure.
- PSO cost is the dominant documented overhead: hitches are flagged at 20 ms, and the miss policy
  trades frame-time stalls for _delayed_ or _substituted_ draws ([PSO precaching][pso-precache]).
- No per-draw CPU figures, ref-counting costs or hashing numbers are public.

## API surface and ergonomics

- **Size:** not measurable — no source consulted. The surface engine programmers see is large:
  `FRHICommandList`, `RHICreate*` resource functions, transition types, `ERHIAccess`, shader
  parameter macros, `FRDGBuilder`, mesh pass processors, vertex factories, uniform-buffer structs.
- **Model:** C++ classes and macros throughout; ref-counted RHI resource objects; a virtual
  per-platform `IRHICommandContext`. No C ABI.
- **Binding from D:** not applicable. The RHI is an engine-internal layer under a source licence,
  not a library; its value to sparkles is architectural.

---

## Strengths

- **Front end / back end split pays off.** Recording platform-agnostic lists on many threads and
  translating them in parallel on another is how Unreal drives D3D12 and Vulkan at scale, and it is
  switchable down to a single thread for debugging.
- **RDG makes barriers a derived quantity.** Declared pass parameters yield split barriers, async-
  compute fences, pass culling, render-pass merging and transient aliasing — with a validation
  layer, an immediate mode, transition logs and a visual inspector.
- **One struct, three jobs.** Shader parameter structs are the shader layout, the binding list and
  the graph's dependency declaration, so the three cannot drift apart.
- **Honest PSO policy.** Precaching turns the PSO explosion into measurable counters (Missed, Hit,
  Too late) and an explicit choice of what a miss costs (skip, substitute, or stall).
- **Breadth.** One renderer across D3D11 through D3D12/Vulkan/Metal/GL ES and consoles, with feature
  levels as the only capability axis engine code reasons about.

## Weaknesses

- **The PSO explosion is managed, not removed.** Two generations of cache, per-RHI cache files,
  driver-cache reload costs that vary by IHV, and a default miss policy that skips draws. This is the
  cost NGA's minimal PSO and Godot's ubershaders ([Godot RenderingDevice][godot]) attack at the root.
- **Bindless arrived late and piecemeal.** Per-platform, per-shader-class configuration, with Vulkan
  requiring all-or-nothing and ray tracing forcing it; the public documentation for enabling it is
  community posts.
- **Legacy surface persists.** D3D11-era state setters, legacy transition states kept for
  compatibility, and feature-level quantisation are visible alongside the modern paths.
- **No device-loss recovery.** A GPU crash ends the process.
- **Opaque to outsiders.** No public source, many API reference pages render client-side, and key
  facts (bindless defaults, upload paths, timeline semaphore use) are not verifiable without the EULA.

## Key design decisions and trade-offs

| Decision                                                  | Rationale                                                                     | Trade-off                                                                                                  |
| --------------------------------------------------------- | ----------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------- |
| Immediate-mode command lists, translated on an RHI thread | Keep the renderer API-agnostic; move driver cost off the render thread        | An extra thread and copy of every command; `Lock`/`Unlock` and some calls must flush or bypass the list    |
| Barriers derived by a render graph, not written by hand   | Split barriers, async compute and aliasing need whole-frame knowledge         | Graph construction cost every frame; debugging needs immediate mode, logs and Insights                     |
| Transient resources aliased by lifetime                   | Memory reuse across a frame without per-pass manual heaps                     | Resource pointers die with the builder; outliving data must be extracted to pools                          |
| Shader parameters as macro-declared C++ structs           | One declaration for shader layout, binding and graph dependencies             | Macro-heavy C++; per-draw parameter differences defeat merging, so data is pushed to shared buffers        |
| PSO precaching at component load, miss = delay the draw   | DX12/Vulkan PSOs cannot be built at draw time without a hitch                 | Visible pop-in instead of stutter; memory pressure handled by discarding PSOs to a slow-on-some-IHVs cache |
| Bindless as a per-platform configuration level            | Ship it where it works (Mac, ray tracing) without rewriting the binding model | Two binding paths coexist; Vulkan all-or-nothing; documentation lags                                       |
| Feature levels as the capability axis                     | Keep the matrix of features × platforms tractable                             | Coarse: a platform that misses one feature drops a whole level                                             |
| Terminate on device loss, invest in diagnosis             | Recovery across a renderer this large is impractical                          | A TDR is a crash; breadcrumbs/DRED/Aftermath are the only remedy                                           |

## Relevance to sparkles

- **Borrow RDG's shape, not its scale.** The useful core is small: passes declare reads and writes,
  barriers and transient aliasing are derived, and a debug mode executes passes as they are added.
  That suits [`sparkles:vulkan`][sp-vulkan] whatever binding model the RHI ends up with, and it is the
  natural home for split barriers or NGA-style [global barriers][c-barriers].
- **Make the parameter struct the single source of truth.** A D struct with UDAs can be shader
  layout, binding list and dependency declaration at once — without macros, by compile-time
  introspection. This fits shaders written in D (`shader-compile`), where the struct is literally
  shared.
- **Avoid the PSO explosion by construction** rather than caching around it: keep pipeline state
  minimal and dynamic where the floor allows (sparkles' targets all have dynamic rendering and most
  dynamic state), and keep material variation in data, not permutations.
- **Plan for device loss explicitly.** Unreal's answer is to terminate; a UI toolkit that must
  survive a driver reset (`ui-vulkan` on desktops) needs a cheaper, recreatable resource set.
- **Expose a null and an immediate mode early.** `-nullrhi` and RDG immediate mode are cheap to build
  and make headless CI (lavapipe) and debugging tractable.

---

## Sources

- [Graphics programming overview (RHI definition, feature levels, state setters)][gfx-overview]
- [Parallel rendering overview (game/render/RHI threads, parallel translation)][parallel]
- [Render Dependency Graph (RDG)][rdg]
- [Mesh drawing pipeline (`FMeshDrawCommand`, GPU Scene, binding frequencies)][mdp]
- [PSO precaching][pso-precache] · [Manually creating bundled PSO caches][pso-bundled]
- [Dealing with a GPU crash][gpu-crash] · [Command-line arguments reference][cmdline]
- [Hardware and software specifications][hw-specs] · [Unreal Engine 5.5 release notes][ue55]
- API reference (client-rendered; search snippets only): [RHI module][api-rhi] ·
  [`ERHIBindlessConfiguration`][api-bindless] · [`FRHIDescriptorRangeDesc`][api-range] ·
  [`ERHIAccess`][api-access] · [`FRHITransition`][api-transition] ·
  [`FShaderParametersMetadata`][api-spm] · [`FShaderParametersMetadata::EUseCase`][api-usecase] ·
  [`FShaderParameterBindings`][api-bindings]
- Epic blog, _Game engines and shader stuttering: Unreal Engine's solution to the problem_
  (February 4, 2025) — [post][stutter-blog] (returned HTTP 403 to our fetcher; content taken from
  [80.lv's report][80lv])
- Epic forums (community and staff posts, marked in the text): [RHI/RDG changes 4.24→5.6][forum-rhi-changes] ·
  [Bindless resources, UE 5.4][forum-bindless] · [Vulkan RT requires bindless, UE 5.5][forum-vk-rt] ·
  [D3D12 non-bindless ray tracing][forum-d3d12-bindless] · [Aftermath dumps in cooked builds][forum-aftermath] ·
  [GPU crash debugging talk, Unreal Fest 2023][forum-crash-talk]
- Related: [No Graphics API][nga] · [Godot RenderingDevice][godot] · [Filament backend][filament] ·
  [NVRHI][nvrhi] · [Concepts][concepts] · [Vulkan render graphs (wrapper survey)][vk-concepts]

<!-- References -->

[gfx-overview]: https://dev.epicgames.com/documentation/en-us/unreal-engine/graphics-programming-overview-for-unreal-engine
[parallel]: https://dev.epicgames.com/documentation/en-us/unreal-engine/parallel-rendering-overview-for-unreal-engine
[rdg]: https://dev.epicgames.com/documentation/en-us/unreal-engine/render-dependency-graph-in-unreal-engine
[mdp]: https://dev.epicgames.com/documentation/en-us/unreal-engine/mesh-drawing-pipeline-in-unreal-engine
[pso-precache]: https://dev.epicgames.com/documentation/en-us/unreal-engine/pso-precaching-for-unreal-engine
[pso-bundled]: https://dev.epicgames.com/documentation/en-us/unreal-engine/manually-creating-bundled-pso-caches-in-unreal-engine
[gpu-crash]: https://dev.epicgames.com/documentation/en-us/unreal-engine/dealing-with-a-gpu-crash-when-using-unreal-engine
[cmdline]: https://dev.epicgames.com/documentation/en-us/unreal-engine/unreal-engine-command-line-arguments-reference
[hw-specs]: https://dev.epicgames.com/documentation/en-us/unreal-engine/hardware-and-software-specifications-for-unreal-engine
[ue55]: https://dev.epicgames.com/documentation/en-us/unreal-engine/unreal-engine-5-5-release-notes
[api-rhi]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RHI
[api-bindless]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RHI/ERHIBindlessConfiguration
[api-range]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RHI/FRHIDescriptorRangeDesc
[api-access]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RHI/ERHIAccess
[api-transition]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RHI/FRHITransition
[api-spm]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RenderCore/FShaderParametersMetadata
[api-usecase]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RenderCore/FShaderParametersMetadata/EUseCase
[api-bindings]: https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/RenderCore/FShaderParameterBindings
[stutter-blog]: https://www.unrealengine.com/en-US/tech-blog/game-engines-and-shader-stuttering-unreal-engines-solution-to-the-problem
[80lv]: https://80.lv/articles/epic-games-devs-on-solutions-to-unreal-engine-5-shader-stuttering-issues
[forum-rhi-changes]: https://forums.unrealengine.com/t/key-changes-to-rhi-task-and-rdg-from-ue4-24-to-ue5-6/2660568
[forum-bindless]: https://forums.unrealengine.com/t/bindless-resources-ue-5-4/1916817
[forum-vk-rt]: https://forums.unrealengine.com/t/vulkan-ray-tracing-pipelines-are-only-supported-in-bindless/2188899
[forum-d3d12-bindless]: https://forums.unrealengine.com/t/disabling-bindless-with-d3d12-causes-a-descriptor-leak-and-a-dma-page-fault/2641329
[forum-aftermath]: https://forums.unrealengine.com/t/aftermath-gpu-crash-hang-dumps-failing-on-standalone-cooked-builds/2738007
[forum-crash-talk]: https://forums.unrealengine.com/t/talks-and-demos-gpu-crash-debugging-in-unreal-engine-tools-techniques-and-best-practices-unreal-fest-2023/1684678
[nga]: ./no-graphics-api/index.md
[godot]: ./godot-rendering-device.md
[filament]: ./filament-backend.md
[nvrhi]: ./nvrhi.md
[concepts]: ./concepts.md
[vk-concepts]: ../vulkan/concepts.md
[sp-vulkan]: ./sparkles-baseline.md
[c-tiers]: ./concepts.md#abstraction-tiers
[c-gpu-pointers]: ./concepts.md#gpu-pointers-buffer-device-address
[c-bindless]: ./concepts.md#bindless-and-descriptor-heaps
[c-binding]: ./concepts.md#binding-models
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-auto]: ./concepts.md#automatic-state-tracking
[c-render-graphs]: ./concepts.md#render-graphs
[c-timeline]: ./concepts.md#timeline-semaphores
[c-tbdr]: ./concepts.md#render-passes-and-tile-based-gpus
[c-xc]: ./concepts.md#shader-cross-compilation
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-device-loss]: ./concepts.md#device-loss
[c-baseline]: ./concepts.md#hardware-baseline
