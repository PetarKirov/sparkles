# bgfx (C++, C99 API)

Branimir Karadžić's "Bring Your Own Engine/Framework" rendering library: a **submission-based** API in which draw calls
carry a 64-bit sort key, are bucketed into numbered views, recorded by per-thread encoders and replayed by a dedicated
render thread against Direct3D 11/12, Metal, OpenGL/GLES/WebGL2, Vulkan, WebGPU (Dawn) or console backends. The
application never sees a command buffer, a pipeline object or a barrier.

| Field             | Value                                                                                                                                                                  |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | C++ implementation; C++ API (`include/bgfx/bgfx.h`) and a generated C99 API (`include/bgfx/c99/bgfx.h`)                                                                |
| License           | BSD-2-Clause                                                                                                                                                           |
| Repository        | [bkaradzic/bgfx][repo] (depends on `bx` and `bimg`)                                                                                                                    |
| Documentation     | [bgfx API reference][docs-api] · [`docs/internals.rst`][internals] · [`docs/tools.rst`][tools] · [examples][examples]                                                  |
| Key authors       | Branimir Karadžić and contributors                                                                                                                                     |
| Category          | [immediate/legacy-style layer][tiers]                                                                                                                                  |
| Backends          | Direct3D 11, Direct3D 12, Metal, OpenGL 4.3+, OpenGL ES 3.0+, WebGL 2.0, Vulkan, WebGPU (Dawn native only), GNM/AGC/NVN (licensed developers), noop ([README][readme]) |
| Hardware floor    | Vulkan 1.1 ([`renderer_vk.cpp`][vk-11]); GL 4.3 / GLES 3.0 / WebGL2; D3D11; Metal on macOS 13+ / iOS 16+; capability bits for everything beyond                        |
| Revision surveyed | [`695330f32141739e79549d340f70bd44abd21266`][repo] (2026-10-27; `BGFX_API_VERSION` 167)                                                                                |

---

## Overview

### What it solves

bgfx predates Vulkan, D3D12 and Metal and was designed to let an engine submit thousands of draws per frame from
several threads without caring which API runs underneath. It keeps the DX9/GL-era state-setting model (`setState`,
`setVertexBuffer`, `setTexture`, `submit`) but changes when and in which order the work happens: everything is recorded
into a frame, sorted, and executed later on a render thread. That is how a GL-era API gets multithreaded submission and
state-change minimization without exposing explicit objects.

### Design philosophy

From the internals documentation ([`docs/internals.rst`][internals]):

> _"On the high level bgfx uses a **declarative API**: the user declares views, their render targets, clear parameters,
> and transforms up front, then submits draw calls in any order. Internally, the sort key ensures that draw calls are
> grouped by view first, then ordered within each view according to the active **view mode**"_

and on submission order: _"the order in which draw calls are submitted does not necessarily match the order in which
they are rendered."_ The README positions it as _"Cross-platform, graphics API agnostic, "Bring Your Own
Engine/Framework" style rendering library"_ ([README][readme]) — it owns no scene, no window and no asset format.

---

## How it works

Public headers: `include/bgfx/bgfx.h` (5,406 lines, C++), `include/bgfx/c99/bgfx.h` (4,999 lines, 226 `BGFX_C_API`
functions plus a `bgfx_interface_vtbl` for dynamic loading), `include/bgfx/defines.h` (state, caps and flag bits). Both
API headers, and every language binding in `bindings/` (C#, D, Zig, C3, Beef, Python, Java), are generated from one
IDL, `scripts/bgfx.idl` ([`docs/idl.rst`][idl]). The core (`src/bgfx.cpp`, `src/bgfx_p.h`; about 17,000 lines) records
frames; backends are `renderer_vk.cpp` (12,941 lines), `renderer_d3d12.cpp` (11,330), `renderer_gl.cpp` (10,881),
`renderer_webgpu.cpp` (8,865), `renderer_d3d11.cpp` (8,404), `renderer_mtl.cpp` (7,730) (`wc -l`).

A frame from [`examples/01-cubes/cubes.cpp`][cubes] — state is set per draw and `submit` emits the draw into view 0:

```cpp
bgfx::setViewTransform(0, view, proj);
bgfx::setViewRect(0, 0, 0, uint16_t(m_width), uint16_t(m_height) );
bgfx::touch(0); // make sure view 0 is cleared even if nothing is submitted

uint64_t state = 0
    | BGFX_STATE_WRITE_R | BGFX_STATE_WRITE_G | BGFX_STATE_WRITE_B | BGFX_STATE_WRITE_A
    | BGFX_STATE_WRITE_Z | BGFX_STATE_DEPTH_TEST_LESS | BGFX_STATE_CULL_CW | BGFX_STATE_MSAA;

for (uint32_t yy = 0; yy < 11; ++yy) {
    for (uint32_t xx = 0; xx < 11; ++xx) {
        float mtx[16];
        bx::mtxRotateXY(mtx, time + xx*0.21f, time + yy*0.37f);
        // … translate …
        bgfx::setTransform(mtx);
        bgfx::setVertexBuffer(0, m_vbh);
        bgfx::setIndexBuffer(ibh);
        bgfx::setState(state);
        bgfx::submit(0, m_program);
    }
}
bgfx::frame(); // hand the frame to the render thread
```

## Resources and memory

- **Typed 16-bit handles** for every object: `BGFX_HANDLE(_name)` is `struct _name { uint16_t idx; }`, with
  `UINT16_MAX` as invalid ([`bgfx.h`][h-handle]). No generation counter, so a stale handle reused for a new object is
  not detected. Pools are compile-time sized (`BGFX_CONFIG_MAX_TEXTURES` 4,096, `…_MAX_VERTEX_BUFFERS` 4,096,
  `…_MAX_FRAME_BUFFERS` 128 — [`src/config.h`][config]).
- **Buffer kinds by update frequency**: static vertex/index buffers (immutable), dynamic vertex/index buffers
  (updatable, also usable as compute storage with `BGFX_BUFFER_COMPUTE_READ_WRITE`), indirect buffers, and
  **transient** vertex/index buffers plus **instance data buffers** — per-frame ring allocations returned as CPU
  pointers. Per [`docs/internals.rst`][internals]: _"pointers obtained from `bgfx::allocTransientVertexBuffer` /
  `bgfx::allocTransientIndexBuffer` are only valid until the next call to `bgfx::frame`."_ Defaults: 6 MiB vertex,
  2 MiB index per frame ([`config.h`][config-transient]).
- **Uploads are by value**: data enters as a `bgfx::Memory` (`alloc`, `copy`, or `makeRef` with a release callback),
  copied into the frame's command stream and uploaded on the render thread before that frame's draws. Resource handles
  are usable immediately: _"The render thread will process the creation command before it processes any draw calls
  that reference the handle"_ ([internals][internals]). No mapping, no heaps, no aliasing, no
  [GPU pointers][c-gpuptr]; the backend allocates (the Vulkan backend keeps a device-memory cache,
  `BGFX_CONFIG_CACHED_DEVICE_MEMORY_ALLOCATIONS_SIZE` 128 MiB).
- **Readback** is asynchronous: `bgfx::readTexture` returns the frame number when data will be ready
  ([`bgfx.h`][h-read]).

## Binding model

Pre-modern slots plus named uniforms ([binding models][c-binding]):

- **Textures** by stage index: `setTexture(stage, samplerUniform, texture, flags)` — up to 16 samplers
  (`BGFX_CONFIG_MAX_TEXTURE_SAMPLERS`), with sampler state as flags on the call (no sampler objects).
- **Compute resources**: `setBuffer(stage, handle, Access::Read|Write|ReadWrite)` and `setImage(stage, texture, mip,
access, format)`.
- **Uniforms are named, typed `vec4` arrays**: `createUniform(name, type)` with `UniformType` `Sampler`, `Vec4`,
  `Mat3`, `Mat4` only ([`bgfx.h`][h-uniformtype]); shader compilers reject `bool`/`int` uniforms ([`tools.rst`][tools]).
  Values are set per draw (`setUniform`) and copied into the encoder's uniform buffer. A newer `UniformFreq` attribute
  — `Draw`, `View`, `Frame` — with `setViewUniform`/frame uniforms lets constants be stored once per view or frame
  rather than per draw ([`bgfx.h`][h-uniformfreq]).
- **Predefined uniforms** (`u_viewRect`, `u_view`, `u_proj`, `u_model`, `u_modelViewProj`, …) are filled by bgfx from
  view and transform state — `setTransform` writes into a per-frame matrix cache.

There is no bindless, no descriptor set or bind group, no [root arguments][c-root]; backends build descriptor sets or
argument tables per draw from the slot state (Vulkan: `vkAllocateDescriptorSets` + `vkUpdateDescriptorSets` per draw
[source][vk-descset]).

## Pipelines and shaders

- **No pipeline objects in the API.** A "program" is a vertex+fragment (or compute) shader pair; everything else is a
  64-bit `state` word plus `rgba` blend factor and stencil words set per draw (`BGFX_STATE_*` bits in
  [`defines.h`][defines]). Backends hash `(state, stencil, vertex layouts, program, instance data, depth bias, …)` into
  native PSOs lazily on first use ([`getPipeline`][vk-getpipe]) — a runtime [PSO cache][c-pso] that hides the
  explosion behind a first-use hitch.
- **Pipeline cache persistence** is delegated to the application through `CallbackI::cacheReadSize`, `cacheRead` and
  `cacheWrite`, keyed by the pipeline hash ([`bgfx.h`][h-cache]; Vulkan reads it per pipeline at
  [`renderer_vk.cpp`][vk-pcache]).
- **Programs are limited to 512** because the sort key spends 9 bits on the program index
  (`BGFX_CONFIG_SORT_KEY_NUM_BITS_PROGRAM` — [`config.h`][config-sort]).
- **Shader language**: bgfx's GLSL dialect compiled by `shaderc`: _"It uses an ANSI C pre-processor to transform the
  GLSL-like language into HLSL"_; differences include a `varying.def.sc` file and `$input`/`$output` declarations,
  `SAMPLER2D` macros, `mul(x, y)` and `vec4_splat` ([`docs/tools.rst`][tools]). `shaderc` targets GLSL/ESSL via
  [glslang][glsl] + [SPIRV-Cross][spirv-cross], HLSL via `d3dcompiler` (DXBC) and [DXC][dxc] (DXIL), MSL via
  SPIRV-Cross, SPIR-V via glslang, WGSL via [Tint][tint] (`tint::SpirvToWgsl` in
  [`shaderc_wgsl.cpp`][shaderc-wgsl]) and PSSL. Output binaries embed uniform reflection, so `createProgram` needs no
  application-side layout description.

## Synchronization

[Automatic][c-autotrack] and coarse. No barriers, layouts, fences or semaphores in the API; ordering is defined by view
order and, within a view, by sort key.

- **Vulkan** uses **global memory barriers**: `setMemoryBarrier` issues a `VkMemoryBarrier` with
  `MEMORY_WRITE → MEMORY_READ|MEMORY_WRITE` between stage masks, with no per-buffer barriers
  ([`renderer_vk.cpp`][vk-membar]). Images keep a tracked current layout and transition on use
  (`texture.setState(cmd, layout)`). Between consecutive compute dispatches it always inserts
  `COMPUTE_SHADER → COMPUTE_SHADER | DRAW_INDIRECT` ([source][vk-computebar]); around blits and at command-buffer kick it
  uses `ALL_COMMANDS` barriers ([source][vk-kick]). This is close to what NGA proposes for buffers
  ([global barriers][c-barriers]) — stage masks only — while still paying for [image layouts][c-layouts].
- **CPU–GPU sync** is the double-buffered frame: _"When the API thread calls `bgfx::frame`, it waits for the render thread
  to finish the previous frame, then swaps the submit and render buffers"_ ([internals][internals]). Transient memory
  and uniform data are per `Frame` object, so no user-visible fences exist; frame latency is bounded by
  `BGFX_CONFIG_MAX_FRAME_LATENCY`.
- **No render graph**; views are the dependency unit, executed in id order (remappable with `setViewOrder`).

## Commands and submission

- **Sort-key bucketing.** Every `submit` encodes `[view | draw | type | …]` into 64 bits; the render thread radix-sorts
  the frame. View modes select the encoding: _Default_ (program, then depth), _Sequential_ (submission order — UI),
  _DepthAscending_ and _DepthDescending_; compute dispatches are always sequential within a view
  ([internals § Sort key layout][internals]; constants in [`bgfx_p.h`][sortkey]). View ids are 16-bit, up to 4,096 (256
  keep storage permanently; [`config.h`][config-views]).
- **Encoders for multithreading.** `bgfx::begin()` returns an `Encoder`; _"By default, bgfx allows up to **8 simultaneous
  encoders** … Each encoder writes into its own `UniformBuffer`, so there is no contention between threads when recording
  draw calls"_ ([internals § Encoder API][internals]). `bgfx::frame` waits for all encoders, then swaps.
- **API thread vs render thread.** With `BGFX_CONFIG_MULTITHREADED` (default except Emscripten) the render thread
  executes the previous frame while the API thread records the next; calling `bgfx::renderFrame` on the main thread
  before `bgfx::init` makes that thread the render thread, the arrangement Metal/AppKit and Android need.
- **No command buffers, passes or queues are exposed**; a view with a framebuffer and clear flags is bgfx's render pass,
  and the Vulkan backend still uses `VkRenderPass` objects ([source][vk-rp]). Default limit 65,535 draws per frame
  (`BGFX_CONFIG_MAX_DRAW_CALLS`, raisable via `Init::limits`).
- **Indirect**: `submit(view, program, indirectBuffer, start, num)` and indirect-count variants (cap
  `BGFX_CAPS_DRAW_INDIRECT_COUNT`); `dispatch` with indirect args for compute. No mesh shaders, no ray tracing, no async
  compute.

## Presentation and device lifecycle

- **bgfx owns the swapchain** from a native window handle in `Init::platformData.nwh` (X11, Wayland, Win32, Cocoa,
  Android); extra windows are `createFrameBuffer(nwh, …)` (cap `BGFX_CAPS_SWAP_CHAIN`). `bgfx::reset(width, height,
flags)` resizes and toggles vsync, MSAA, HDR10, sRGB backbuffer and the transparent backbuffer.
- **Headless** is built in: _"If `NULL`, bgfx will create a headless"_ device ([`bgfx.h`][h-nwh]); the `noop` renderer
  runs the whole API without a GPU.
- **Device loss is reported, not recovered.** `Fatal::DeviceLost` goes to `CallbackI::fatal`, documented as _"called on
  unrecoverable errors. It's not safe to continue … inform the user and terminate the application"_
  ([`bgfx.h`][h-fatal]). The Vulkan backend latches `m_lost` on `VK_ERROR_DEVICE_LOST` and reports once
  ([`renderer_vk.cpp`][vk-lost]); D3D11/D3D12 call `handleDeviceLost` on `DXGI_ERROR_DEVICE_REMOVED`. Pending readbacks
  report the loss instead of completing. See [device loss][c-devloss].

## Portability and hardware floor

- **Broadest backend list in the survey**, including consoles behind NDAs and WebGL2 for the web (WebGPU only through
  Dawn native, not in browsers — [README][readme]).
- **Capability bits** (`bgfx::getCaps()`) gate compute, image read/write, indirect and indirect-count, 32-bit indices,
  texture cube arrays, conservative raster, VRS, fragment ordering, HDR10, NVIDIA Reflex low latency (`LOW_LATENCY`),
  video decode and more ([`defines.h`][defines-caps]); per-format caps cover sampling, sRGB, MSAA, image R/W and mip
  autogeneration. The application branches on caps — the opposite of SDL GPU's "never branch" stance.
- **Floors**: Vulkan 1.1 (devices below are skipped — [source][vk-11]), GL 4.3, GLES 3.0, D3D11, Metal on macOS 13+ /
  iOS 16+. Default backend per platform: D3D12 on Windows, Vulkan on Linux, Metal on macOS ([internals][internals]).
- **Tilers**: views with clear flags map to render-pass load ops; the GLES backend serves older mobile GPUs that no
  Vulkan-1.3-only RHI reaches. Software rasterizers work wherever the native API does (lavapipe via Vulkan, WARP via
  D3D).

## Tooling and validation

- **No validation layer of its own** beyond `BX_ASSERT`/`BX_TRACE` in debug builds and `Fatal::DebugCheck`; it relies on
  native layers. Debug names (`setName`), markers (`setMarker`) and view names flow into captures.
- **RenderDoc in-process**: `src/debug_renderdoc.cpp` loads the RenderDoc API and binds capture keys (F11 by default,
  `BGFX_CONFIG_RENDERDOC_CAPTURE_KEYS`); `CallbackI::captureBegin/captureFrame` stream frames to the application.
- **Built-in diagnostics**: `BGFX_DEBUG_STATS` (on-screen stats), `BGFX_DEBUG_PROFILER` (per-view GPU/CPU timings in
  `bgfx::Stats`), `BGFX_DEBUG_TEXT` (debug text overlay), `BGFX_DEBUG_WIREFRAME`, and `BGFX_DEBUG_IFH` — _"infinitely
  fast hardware test. No draw calls will be submitted to driver"_ ([`defines.h`][defines-debug]) — which isolates bgfx's
  own CPU cost from the driver's.

## Overhead

No recent published numbers were found; `examples/17-drawstress` and `BGFX_DEBUG_IFH` exist to measure it locally.
Structural costs:

- **Two passes over every draw**: record (state + uniforms copied into the encoder) and replay (radix sort, then state
  diffing against the previous draw on the render thread). The sort is what buys state-change minimization; for
  Sequential views it is pure overhead.
- **Per-draw descriptor allocation** on Vulkan (`vkAllocateDescriptorSets` per draw with changed bindings) and a hash
  lookup per draw for the PSO.
- **One frame of latency by design** in multithreaded mode (the API thread records frame N+1 while the render thread
  submits frame N), on top of the GPU's frames in flight.
- **No reference counting**; handles are indices and destruction is deferred through the frame's command stream.

## API surface and ergonomics

- **C99 API** (`bgfx_*` functions, `bgfx_*_handle_t` structs, `bgfx_encoder_t*`) generated from the IDL, plus a
  versioned `bgfx_interface_vtbl` (`bgfx_get_interface(BGFX_API_VERSION)`) for dynamic loading — straightforward to bind
  from any language.
- **The callback interface is a C++ abstract class** (`bgfx::CallbackI`, `bgfx::AllocatorI`); the C99 header mirrors it
  as structs of function pointers (`bgfx_callback_vtbl`).
- **State is a bag of 64-bit flags** — compact, but type-unsafe and macro-heavy (`BGFX_STATE_BLEND_FUNC(...)`).
- **D bindings**: the repository ships generated D bindings in [`bindings/d`][d-bindings] (`package.d`, `impl.d`; API
  version 167) that target the [BindBC/bindbc-bgfx][bindbc-bgfx] runtime (`import bindbc.bgfx.config`). Unlike most
  BindBC packages, they bind the **C++ API** through `extern(C++, "bgfx")` (199 occurrences of `C++, "bgfx"` in
  `bindings/d/package.d`), not the C99 header — so they depend on D's C++ name mangling matching the compiler that built
  bgfx. The published `bindbc-bgfx` package lags: its `source/bgfx/package.d` is at `apiVersion = 129` (last commit
  2025-10-10), while bgfx is at 167; in-tree regeneration is the current path.

---

## Strengths

- **Multithreaded submission without explicit command buffers**: encoders plus a render thread give parallel recording
  and API/driver overlap behind an immediate-style API.
- **Sort-key bucketing** makes draw order a declared property (view mode) instead of a recording discipline, and
  minimizes state changes for free.
- **Widest platform reach**, from GLES 3.0 and WebGL2 to D3D12, Vulkan and consoles; headless and noop renderers.
- **Single IDL** generating C++, C99 and many language bindings, kept in sync with the implementation.
- **Mature tooling**: in-process RenderDoc, stats/profiler overlays, IFH mode, pipeline-cache callback.
- **Coarse global barriers on Vulkan** — empirical evidence that per-buffer barriers are unnecessary for a large class of
  workloads.

## Weaknesses

- **GL-era abstraction**: no PSOs, no bindless, no GPU pointers, `vec4`-only uniforms, 16 sampler slots, 512 programs —
  modern GPU-driven techniques do not fit.
- **Runtime PSO creation** from state hashes: first-use hitches unless the cache callback is primed.
- **Extra frame of latency** and a double copy of all per-draw data in multithreaded mode.
- **Non-generational 16-bit handles**: stale handles go undetected.
- **Custom shader dialect** with macro-based quirks and a mandatory `varying.def.sc`; no compute-first or modern-language
  path.
- **Device loss is fatal**; the documented response is to terminate.
- **WebGPU backend is Dawn-native only**; browsers get WebGL2.

## Key design decisions and trade-offs

| Decision                                            | Rationale                                                                  | Trade-off                                                                   |
| --------------------------------------------------- | -------------------------------------------------------------------------- | --------------------------------------------------------------------------- |
| 64-bit sort keys, views as buckets                  | Submission order decoupled from execution; state changes minimized by sort | Sort cost per frame; 512-program cap; ordering must be declared per view    |
| API thread + render thread, double-buffered frames  | API/driver overlap on any backend, including GL                            | One frame of added latency; all per-draw data copied                        |
| Encoders (default 8) instead of command buffers     | Parallel recording without exposing native command-buffer semantics        | Encoders merge into one frame; no secondary queues, no async compute        |
| State words + lazy PSO hashing                      | Keeps the immediate API on PSO-based backends                              | First-use compile hitches; hash per draw; cache persistence left to the app |
| Global memory barriers + tracked image layouts (VK) | Simple, always correct for one queue                                       | Over-synchronizes compute chains (barrier after every dispatch)             |
| One IDL for C++, C99 and bindings                   | Bindings never drift from the implementation                               | D bindings chose `extern(C++)`, tying them to C++ ABI details               |
| Own shader dialect and `shaderc`                    | One source for every backend, uniform reflection embedded in binaries      | Non-standard GLSL; preprocessor tricks; limited uniform types               |

## Relevance to sparkles

- **Borrow sort keys for the 2D canvas.** `libs/ui-vulkan` draws layered UI; a bgfx-style key
  (`layer | pipeline | texture | sequence`) with a sequential mode for painter's order gives batching without changing
  the widget-facing API.
- **Borrow the record/replay split** for off-main-thread recording: widgets record into per-thread encoders, one thread
  owns the Vulkan queue. sparkles' event-loop design (`sparkles:event-horizon`) favours exactly one owner per resource.
- **Borrow `IFH` mode** — a "submit nothing to the driver" switch is a cheap way to separate RHI cost from driver cost
  in the terminal renderer's benchmarks.
- **Avoid lazy PSO hashing and `vec4` uniforms**; sparkles controls its shaders (D → SPIR-V) and can create pipelines
  up front.
- **Avoid binding bgfx from D through `extern(C++)`**: if sparkles ever wraps bgfx, bind the C99 header (or the
  `bgfx_interface_vtbl`) with ImportC, per the repository's
  [ImportC guideline][importc].
- Global barriers working in production on Vulkan supports the NGA position that a D RHI can offer stage-mask-only
  barriers for buffers.

## Sources

- [bkaradzic/bgfx at the surveyed revision][repo]
- [`docs/internals.rst` — sort keys, threads, encoders, transient buffers][internals]
- [`docs/tools.rst` — `shaderc` and the shader dialect][tools]
- [`include/bgfx/bgfx.h`][h] · [`include/bgfx/c99/bgfx.h`][c99] · [`include/bgfx/defines.h`][defines]
- [`src/config.h` — limits][config]
- [`src/renderer_vk.cpp` — barriers, pipelines, device loss][vk]
- [`tools/shaderc/shaderc_wgsl.cpp` — Tint-based WGSL output][shaderc-wgsl]
- [`examples/01-cubes/cubes.cpp`][cubes]
- [bgfx API reference][docs-api]
- [`bindings/d` — generated D bindings][d-bindings] · [BindBC/bindbc-bgfx][bindbc-bgfx]
- [Christer Ericson, "Order your graphics draw calls around!" — the sort-key technique bgfx cites][ericson]
- Related: [concepts][concepts] · [comparison][comparison] · [sokol-gfx][sokol] · [SDL GPU][sdl-gpu] ·
  [Diligent][diligent] · [The Forge][forge]

<!-- References -->

[repo]: https://github.com/bkaradzic/bgfx/tree/695330f32141739e79549d340f70bd44abd21266
[readme]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/README.md#L37-L53
[internals]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/docs/internals.rst
[tools]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/docs/tools.rst#L61-L83
[idl]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/docs/idl.rst
[examples]: https://github.com/bkaradzic/bgfx/tree/695330f32141739e79549d340f70bd44abd21266/examples
[cubes]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/examples/01-cubes/cubes.cpp#L286-L341
[h]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h
[h-handle]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L22-L26
[h-uniformfreq]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L314-L326
[h-uniformtype]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L291-L307
[h-nwh]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L726-L727
[h-fatal]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L2212-L2235
[h-cache]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L2305-L2334
[h-read]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/bgfx.h#L3700-L3726
[c99]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/c99/bgfx.h
[defines]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/defines.h
[defines-debug]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/defines.h#L266-L274
[defines-caps]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/include/bgfx/defines.h#L483-L506
[config]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/config.h
[config-sort]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/config.h#L402-L421
[config-views]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/config.h#L423-L435
[config-transient]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/config.h#L534-L543
[sortkey]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/bgfx_p.h#L1335-L1390
[vk]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp
[vk-membar]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L1055-L1080
[vk-11]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L1773-L1776
[vk-lost]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L2884-L2900
[vk-rp]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L4310
[vk-descset]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L5241-L5260
[vk-getpipe]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L4887-L4990
[vk-pcache]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L5122-L5150
[vk-kick]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L10923-L10936
[vk-computebar]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/src/renderer_vk.cpp#L11986-L11994
[shaderc-wgsl]: https://github.com/bkaradzic/bgfx/blob/695330f32141739e79549d340f70bd44abd21266/tools/shaderc/shaderc_wgsl.cpp#L775-L795
[d-bindings]: https://github.com/bkaradzic/bgfx/tree/695330f32141739e79549d340f70bd44abd21266/bindings/d
[bindbc-bgfx]: https://github.com/BindBC/bindbc-bgfx/tree/5964d398bfb65268871e2ea9b1c0cb23ac5dd0dc
[docs-api]: https://bkaradzic.github.io/bgfx/bgfx.html
[ericson]: http://realtimecollisiondetection.net/blog/?p=86
[tiers]: ./concepts.md#abstraction-tiers
[c-gpuptr]: ./concepts.md#gpu-pointers-buffer-device-address
[c-binding]: ./concepts.md#binding-models
[c-root]: ./concepts.md#root-arguments
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-barriers]: ./concepts.md#barriers-resource-lists-vs-global
[c-layouts]: ./concepts.md#image-layouts
[c-autotrack]: ./concepts.md#automatic-state-tracking
[c-devloss]: ./concepts.md#device-loss
[concepts]: ./concepts.md
[comparison]: ./comparison.md
[sokol]: ./sokol-gfx.md
[sdl-gpu]: ./sdl-gpu.md
[diligent]: ./diligent.md
[forge]: ./the-forge.md
[importc]: ../../guidelines/importc-c-libraries.md
[glsl]: ../shading-languages/glsl.md
[spirv-cross]: ../shading-languages/spirv-cross.md
[dxc]: ../shading-languages/dxc.md
[tint]: ../shading-languages/tint.md
