# The sparkles baseline (D)

The system under improvement: what sparkles already has between its toolkit and the GPU — a Vulkan binding with a device-memory sub-allocator, a window-system bridge that owns devices, swapchains and frame synchronization, a 2D canvas renderer, and a D→SPIR-V shader pipeline — read as if it were an RHI, so that every other page of this catalog can be compared against it.

| Field             | Value                                                                                                                                                                                                                                                                              |
| ----------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Language          | D (LDC and DMD for the host; the dcompute-enabled `ldc2-vulkan` for the device build)                                                                                                                                                                                              |
| License           | BSL-1.0                                                                                                                                                                                                                                                                            |
| Repository        | this repository: [`libs/vulkan`][pkg-vulkan], [`libs/vulkan-wsi`][pkg-vulkan-wsi], [`libs/wsi`][pkg-wsi], [`libs/ui-vulkan`][pkg-ui-vulkan], [`libs/shaders`][pkg-shaders], [`apps/shader-compile`][pkg-shader-compile], with the host in [`libs/ui-app`][native-loop]             |
| Documentation     | [package catalog][packages]; specifications [`ui-vulkan`][uv-spec], [`vulkan` memory][vkm], [`shaders`][shaders-spec], [window-system integration][wsi-spec], [`ui-app` resilience][res]; library docs [`ui-vulkan`][docs-ui-vulkan], [`wsi`][docs-wsi], [`shaders`][docs-shaders] |
| Key authors       | Petar Kirov and the repository's contributors                                                                                                                                                                                                                                      |
| Category          | not an RHI: a single-backend Vulkan stack with one consumer-shaped renderer (a 2D canvas). Closest tier: [thin cross-API layer][tiers] without the cross-API part — explicit barriers, no tracking                                                                                 |
| Backends          | Vulkan only (MoltenVK on macOS); the raylib canvas (OpenGL, through `spirv-cross`-generated GLSL) is the compatibility arm                                                                                                                                                         |
| Hardware floor    | Vulkan 1.1 device with a graphics queue (`UVK2`); dynamic rendering used where offered, a render pass otherwise. The reference phone (Adreno 660) reports **Vulkan 1.1.128** ([`UVX10`][uv-decisions])                                                                             |
| Revision surveyed | `main` at `b7f47bba0ce37dbb8aac1400891819ed16e0077c` (2026-12-11); pending changes on pull request [#829][pr829] (branch `pre-text-comparison`, head `dd228e83c6e59f6ecdb396fd3a81c7e6c290b471`) are marked _pending #829_                                                         |

> [!NOTE]
> This page adapts the catalog's deep-dive skeleton. The subject is a codebase, not a
> published RHI, so there is no "hello triangle" in a public header and no
> measured-overhead literature; the spine is kept because every dimension still
> has an answer, and the `Relevance to sparkles` section becomes
> [Requirements from current consumers](#requirements-from-current-consumers) plus
> [What a sparkles RHI must keep](#what-a-sparkles-rhi-must-keep).

---

## Overview

### What it solves

Sparkles grew its GPU stack bottom-up for one job: drawing `sparkles:ui`'s display list — boxes, borders, glyphs, images, effects — on its own window system, `sparkles:wsi`, without raylib, on Linux, macOS, Windows and Android. The [ui-vulkan specification][uv-spec] states the scope in its abstract:

> "It implements the toolkit's drawing contract — filled and rounded boxes, borders, rules, scrollbars, clipping, images and text — by recording commands into a target image its host supplies each frame."

There is therefore no general-purpose resource or pipeline API anywhere in the tree. What exists is split by ownership:

| Layer                         | Package                                                                                   | Owns                                                                                                                                                                                                                                                 |
| ----------------------------- | ----------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Binding                       | [`sparkles:vulkan`][pkg-vulkan] (3,445 lines)                                             | `vulkan.h` through ImportC under `VK_NO_PROTOTYPES`, loader discovery, per-instance/per-device dispatch tables, compile-time `sType`, `VkResult` as `Expected`, and the device-memory sub-allocator ([`memory.d`][memory-d], [spec][vkm])            |
| Renderer bridge               | [`sparkles:vulkan-wsi`][pkg-vulkan-wsi] (9,064)                                           | instance/surface/device/queue selection, command pools, frame synchronization ([`frame.d`][frame-d]), swapchain decisions and retirement ([`swapchain.d`][swapchain-d]), present ids/waits/timing, a GPU timestamp profiler, the pipeline cache file |
| Window system                 | [`sparkles:wsi`][pkg-wsi] (19,604)                                                        | Wayland, X11, Win32, AppKit and Android windows and events on Event Horizon's single wait; typed native handles the bridge turns into surfaces                                                                                                       |
| Renderer                      | [`sparkles:ui-vulkan`][pkg-ui-vulkan] (12,735)                                            | the canvas: pipelines, samplers, descriptor pools, glyph atlas, image cache, uploads, the instanced-quad batcher ([`painter.d`][painter-d]) and the effect chain ([`effect_chain.d`][effect-chain-d])                                                |
| Shader vocabulary + toolchain | [`sparkles:shaders`][pkg-shaders] (2,535), [`shader-compile`][pkg-shader-compile] (2,528) | GLSL-shaped D types with CPU twins; the build step that compiles `@compute`-marked D modules to SPIR-V with `ldc2-vulkan`, validates them, and cross-compiles fragment entry points to GLSL 330 / ES 100 for raylib                                  |
| Host                          | [`sparkles:ui-app`][native-loop]                                                          | the native arm's frame loop: acquire, record, submit, present; pacing; recovery from lost surfaces and devices ([resilience spec][res])                                                                                                              |

Line counts are of `src/` only, counted with `find <dir> -name '*.d' -print0 | xargs -0 cat | wc -l` at the surveyed revision; `ui-vulkan`'s includes 2,770 lines of `*_test.d` modules.

### Design philosophy

Three stances recur in the specifications and the code:

1. **The renderer never presents and never decides when to draw.** `UVK` §1 makes the canvas a recorder into a command buffer and a target image the host supplies; acquiring, submitting, presenting and pacing are the host's ([`UVK3`–`UVK4`][uv-spec]). An RHI that sparkles adopts would sit _under_ that seam, not replace it.
2. **Scopes, not reference counts.** Every GPU object belongs to exactly one of five scopes — process, window, device, surface, frame — and "a device- or surface-scoped object is a cache: it must be derivable at any time from process-scoped state" ([resilience spec, §1][res]). Device loss is then a scope ending, not an error path.
3. **Shaders are D, with a CPU twin.** The canvas's vertex function and coverage functions are ordinary D that the host calls in tests against supersampled oracles ([`shading.d`][shading-d]); only sampling lives in the device-only [`canvas_fragment.d`][canvas-fragment-d]. This is what [`UVX4`][uv-decisions] chose, and it constrains every shader-side RHI feature to what the [dcompute fork][dcompute] can emit.

## How it works

One frame on the native arm, as [`native_loop.d`][native-loop] drives it and [`UVK4`][uv-spec] specifies it:

1. The host waits on the frame slot's fence (2 slots by default, `FrameSync.defaultFramesInFlight`), acquires a swapchain image, and begins the slot's command buffer.
2. `canvas.beginFrame(target, commands, slot, metrics, ground)` resets the slot's frame arena; the toolkit's immediate interpreter calls the canvas's `isCanvas` methods, and the [`Painter`][painter-d] turns each operation into fixed-size `Instance` records grouped into `DrawRun`s.
3. `canvas.endFrame()` records, in order: staged uploads with their barriers; a transition of the target to the colour-attachment layout; one rendering pass (dynamic rendering, or the canvas's own render pass); a transition to the layout the host named. It returns a degradation report.
4. The host submits (waiting on the acquire semaphore at colour-attachment output, signalling the slot's fence and the image's `renderFinished` semaphore) and presents.

The whole draw loop of a frame is a handful of commands per run — from [`canvas.d`][canvas-d] (lines 596–637 at the surveyed revision, abridged):

```d
device_.cmdPushConstants(commands_, pipelines_.layout, canvasViewStages, 0, push.length, push.ptr);
device_.cmdBindVertexBuffers(commands_, 0, 1, &buffer, &offset);   // the slot's arena buffer
foreach (run; runs)
{
    device_.cmdSetBlendConstants(commands_, weights.ptr);          // paint (ones) or erase (zeros)
    device_.cmdSetScissor(commands_, 0, 1, &scissor);
    device_.cmdBindDescriptorSets(commands_, /* … */ 1, &set, 0, null);
    device_.cmdDraw(commands_, 4, run.count, 0, run.first);        // one strip, `count` instances
}
```

Each `Instance` is five `vec4`s (80 bytes: box, fill, edge, shape, texture rectangle — [`shading.d`][shading-d]); one vertex function expands it into a four-vertex strip and one fragment function shades it by `QuadKind` (`solid`, `roundedBox`, `arrow`, `coverageGlyph`, `colourGlyph`, `image`, `shadow`, `outside`).

---

## Resources and memory

- **Buffers and images are Vulkan objects** bound to memory from `sparkles:vulkan`'s sub-allocator ([`resources.d`][resources-d]); "the canvas makes no `vkAllocateMemory` call of its own" ([`UVK27`][uv-spec]). There are no [GPU pointers][c-bda]: no buffer device address is requested or used anywhere in the stack (`grep` for `BufferDeviceAddress` in `libs/` finds nothing at the surveyed revision).
- **The sub-allocator** ([memory spec][vkm]) is shaped like `std.experimental.allocator`: `alignedAllocate`/`deallocate`/`owns`/`deallocateAll` with `Ternary` answers, fixed-size blocks tracked by a CPU-side bitmap per device allocation (`VKM3`, `VKM4`), separate linear and optimal pools so `bufferImageGranularity` never constrains placement (`VKM5`), dedicated allocations where the driver prefers them (`VKM8`), one spare empty allocation kept (`VKM7`), and a count against `maxMemoryAllocationCount` (`VKM11`). Defragmentation, sparse binding, aliasing of transient attachments and memory budgets are explicitly out of scope.
- **Mapping is persistent**: "A host-visible device allocation must be mapped once, when it is made" (`VKM9`); non-coherent memory is flushed in `nonCoherentAtomSize` units.
- **Per-frame data is a bump allocator.** `FrameArena` keeps one persistently mapped range per frame slot (1 MiB by default, `CanvasConfig.frameArenaBytes`), grows by extra ranges, and resets the slot at once (`VKM10`); [`frame_buffers.d`][frame-buffers-d] puts a `VkBuffer` over each range. Instances and staged uploads both live there (`UVK28`). This is the [staging path][c-upload] in its classic form: no ReBAR detection, no `HOST_VISIBLE | DEVICE_LOCAL` preference for images, no host image copy.
- **Uploads** ([`upload.d`][upload-d]) are staged into the slot's arena, then recorded first in the command buffer as image barrier → `vkCmdCopyBufferToImage` → image barrier, per copy, in staging order (`UVK30`). A frame's uploads are capped by a budget (16 MiB default, `UVK29`); an image that does not fit draws a placeholder, counts as `imageDeferred`, and asks for another frame (`UVK25`).
- **Textures** are `R8_UNORM` coverage atlas pages and `R8G8B8A8_UNORM` colour pages (1024×1024, [`glyph_atlas.d`][glyph-atlas-d]), `R8G8B8A8_UNORM` images, and an `R32G32B32A32_SFLOAT` per-slot geometry image for analytic glyph coverage. _Pending #829:_ images with a translucent texel upload premultiplied as `R16G16B16A16_SFLOAT`, others premultiplied in bytes (revised `UVK24`).

## Binding model

Classic Vulkan [descriptor sets][c-binding], sized for exactly one shader:

- One descriptor-set layout with five bindings — three `SAMPLED_IMAGE` (coverage page, colour page, image) and two `SAMPLER` (nearest, linear) — plus one push-constant range (`CanvasView`: extent and turn) ([`pipelines.d`][pipelines-d], lines 140–161).
- Sets come from per-slot `VkDescriptorPool`s and are written per distinct `BoundImages` triple per frame, then reused within the frame ([`canvas.d`][canvas-d] `setFor`); pools are reset when the slot comes round. The effect chain does the same with its own per-slot pools.
- A draw run ends wherever the bound image triple or the scissor changes ([`UVX5`][uv-decisions]): "Painter's order costs a draw call where images alternate, which atlas pages keep rare."
- **Bindless is not reachable today**, and not by choice of API: `UVX5` records that the shaders slice offers "sampled images at numbered bindings without arrays", and that "storage-buffer vertex pulling would wait for the shaders plan's storage milestone". The `sparkles:shaders` capability set (`Cap` in [`capabilities.d`][capabilities-d]) has `sampledImages`, `uniformBlocks` and `pushConstants` but no storage buffers, no descriptor arrays and no physical pointers; the `vulkan13` and `vulkan11` profiles both deny `int64`. A [root-argument][c-root] design that passes one 64-bit pointer is therefore blocked in the shader compiler before it is blocked in any driver.

## Pipelines and shaders

- **Pipelines** are created once per device and per target format (with a render pass where there is no dynamic rendering), and survive a lost surface (`UVK26`). Dynamic state is viewport, scissor and blend constants; blending is fixed premultiplied-over with the source weighted by the blend constants, so one pipeline both paints and erases (`UVK41`) ([`pipelines.d`][pipelines-d] lines 345–367). That is the [PSO problem][c-pso] at its smallest: a 2D canvas needs one graphics pipeline per format plus the analytic-coverage variant and the effect passes.
- **Pipeline caching** goes through a `VkPipelineCache` loaded from and saved to a file by the host (`VulkanDevice.loadPipelineCache`, `savePipelines` in [`native_loop.d`][native-loop]); pipeline-creation feedback is recorded unless suppressed (`CanvasConfig.suppressPipelineFeedback`).
- **Shaders** are D. The canvas's `canvasVertex` (an `@vertex` function taking `@input vec4`s and `PushConstants!CanvasView`) and its fragment function are compiled by [`shader-compile`][pkg-shader-compile] with `ldc2-vulkan` (`-mdcompute-targets=vulkan-130`, the `shaders` configuration of [`libs/ui-vulkan/dub.sdl`][ui-vulkan-dub]) into SPIR-V under two profiles: `vulkan13` (SPIR-V 1.6) and `vulkan11` (SPIR-V 1.3, the floor of `VP_ANDROID_baseline_2022`); the canvas loads the one its device's version takes ([`UVQ3`][uv-decisions]). The generated SPIR-V is string-imported from the git-ignored `generated/shaders/`.
- **Cross-compilation** runs the other way for the raylib arm: `shader-compile` cross-compiles every `@fragment` entry point with `spirv-cross` to GLSL 330 and ES 100 and proves each with glslang ([package catalog][packages]). The [toolchain itself is pinned][shader-pin] (`nix/shader-compile-pin.json`, `rev` `f7bf20eb2f906d094b3c04f9195bf107afa53e84`) for Nix's prebuilt shaders, and CI's `shader-compile-agrees` check fails when the working tree's tool writes other shaders than the pinned one ([AGENTS pitfalls][agents]).
- **Reflection** exists only where the toolkit hands the renderer opaque SPIR-V: [`spirv_interface.d`][spirv-interface-d] reads an effect pass's entry point, input locations, descriptor bindings and uniform-block member offsets from debug names and decorations, which `shader-compile` always emits (`SHR8`). The canvas's own shaders need none: binding numbers come from one D `enum Binding` that both the layout and the fragment function's `@binding`s name, "so the two cannot disagree".
- **Stages**: vertex and fragment only. There is no compute pipeline, no mesh shading and no ray tracing anywhere in the renderer; `@compute` in the source is dcompute's module marker, not a stage.

## Synchronization

- **Explicit, per-resource, synchronization1.** Every barrier is a `vkCmdPipelineBarrier` with one `VkImageMemoryBarrier` and an old/new [layout][c-layouts] ([`upload.d`][upload-d] `transition`). No `VK_KHR_synchronization2` is used — the reference phone lacks it ([`UVX10`][uv-decisions]) — and there is no [automatic state tracking][c-tracking] and no [render graph][c-graph]: the canvas knows statically what each frame does (uploads, then one pass, plus effect brackets) and writes the barriers by hand.
- **Ordering rules are specified, not discovered**: uploads before the pass with a transfer-write → fragment-read barrier, and atlas pages append-only while any frame in flight samples them (`UVK30`); nothing freed under the GPU (`UVK31`, a per-slot deferred-destruction list).
- **CPU–GPU sync is binary semaphores and fences.** [`frame.d`][frame-d] sizes `imageAvailable` and `inFlight` per frame slot and `renderFinished` **per swapchain image**, and tracks which fence guards each image (`waitForImage`) — the module's documentation explains why that last one "is routinely got wrong". No [timeline semaphore][c-timeline] is created anywhere in `libs/`.
- **One queue.** The device is created with one graphics+present queue; there is no async compute or transfer queue, and so no queue-ownership transfers.

## Commands and submission

- **Command buffers** come from `sparkles:vulkan-wsi`'s backend-neutral command pool, one per frame slot, re-recorded every frame — already the [transient command buffer][c-transient] pattern in practice, through the persistent-object API.
- **Recording is single-threaded** on the rendering thread. CPU parallelism exists one level up: glyph rasterization runs as bounded batches on Event Horizon workers ([`raster_batch.d`][raster-batch-d]: "Atlas placement and GPU uploads stay on the rendering thread").
- **Render passes**: dynamic rendering through Vulkan 1.3 or `VK_KHR_dynamic_rendering` where offered; otherwise a `VkRenderPass` owned per target format with imageless framebuffers where the device has them, so a new swapchain image needs no new framebuffer ([`UVK2`, `UVX10`][uv-decisions]). Effects run only on the dynamic-rendering path; elsewhere they degrade and are counted (`UVK15`).
- **No indirect or GPU-driven work**: every draw is a direct `vkCmdDraw` of 4 vertices × `run.count` instances.

## Presentation and device lifecycle

- **Swapchain** decisions live in [`swapchain.d`][swapchain-d] (1,479 lines): present-mode choice (`FIFO`, the only guaranteed mode, unless `MAILBOX` is asked for and offered), pre-rotation for turned Android panels (`UVK39`), a swapchain kept larger than the window during interactive resize with a drawn part (`UVK43`), `VK_SUBOPTIMAL_KHR` drawn-and-presented before a rebuild, and retirement of old swapchains and semaphores only after a presentation proves them unused (epochs, `reapThrough`). Images are created with `TRANSFER_SRC` where the surface allows it, "so a frame can be read" (lines 592–596).
- **Pacing** is per window system ([`native_loop.d`][native-loop], around line 1515): Wayland by the compositor's frame callbacks, Android by `AChoreographer`, AppKit by the view's display link, X11 unpaced on a FIFO swapchain and paced by present wait. The device side offers `VK_KHR_present_id`/`present_wait` and their `2` versions, `VK_EXT_present_timing` ([`present_timing.d`][present-timing-d]) and `VK_GOOGLE_display_timing` on Android ([`display_timing.d`][display-timing-d]). _Pending #829:_ a `FramePacing` enum in `RunConfig` — `events` (draw when something happens, the default) or `display` (draw every refresh).
- **Device loss is a scope ending.** Any `VK_ERROR_DEVICE_LOST` from acquire, record, submit or present becomes `FrameOutcome.deviceLost`; the lifecycle enters `recovering`, ends the device scope, creates a new device and canvas and redraws the lost frame with no application-visible event ([`RES20`][res]); more than three losses within ten seconds stop the run as a `lossStorm` (`maxLosses`, `lossWindow` in [`lifecycle.d`][lifecycle-d]). `--debug lose-device-at=N` injects a loss — a lost device "which no software driver produces on demand". The canvas's own contract: on device loss "every operation must fail with that cause and leave the canvas destroyable. A canvas built on a new device afterwards must draw the same frame identically" (`UVK33`). _Pending #829:_ `Canvas.generation()`, "this canvas's number among every canvas `create` has made in the process, from 1", so a caller holding per-canvas handles (flow faces) can detect in O(1) that they name nothing on the recovered canvas.
- **Headless** use is first-class: the `ui-vulkan` test `Rig` ([`testing.d`][uv-testing-d]) opens a headless device with the validation layer, the sub-allocator, a canvas and an offscreen target; `--debug shot=PATH` captures a native-arm app.

## Portability and hardware floor

| Platform      | Window system / surface                                     | Status at the surveyed revision                                                                                                                                                                       |
| ------------- | ----------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Linux Wayland | `sparkles:wsi` Wayland, `VK_KHR_wayland_surface`            | native arm; ICD calls bracketed by the WSI native-I/O borrow "so Mesa cannot deadlock against Event Horizon's prepared read" ([package catalog][packages])                                            |
| Linux X11     | XCB, `VK_KHR_xcb_surface`                                   | native arm, paced by present wait                                                                                                                                                                     |
| macOS         | AppKit, `VK_EXT_metal_surface` on the view's `CAMetalLayer` | native arm through MoltenVK and the portability handshake ([how-to][run-on-macos])                                                                                                                    |
| Android       | `sparkles:wsi` Android, `VK_KHR_android_surface`            | native arm; emulator through SwiftShader (`-gpu swiftshader_indirect`), devices: Xiaomi 2107113SG (Adreno 660, Vulkan 1.1.128), Moto e13 (Mali), a Xiaomi Pad (Adreno) ([profiling spec, PRF13][prf]) |
| Windows       | `sparkles:wsi` Win32, `VK_KHR_win32_surface`                | window system and surface exist; the `ui-app` native arm refuses it: "the native arm runs on Wayland, X11, AppKit and Android only so far" ([`native_loop.d`][native-loop])                           |
| CI            | headless, lavapipe                                          | readback tests on Mesa's software rasterizer with the Khronos validation layer                                                                                                                        |

The floor is set by real devices, not by a desired API: the reference phone's driver exposes Vulkan 1.1 with neither `VK_KHR_dynamic_rendering` nor `VK_KHR_synchronization2` ([`UVX10`][uv-decisions]), which is why the canvas keeps a render-pass path, a SPIR-V 1.3 profile and synchronization1 barriers. That is the [hardware-baseline][c-baseline] tension in one data point: an Adreno 660 is newer than the Adreno 650 that "No Graphics API" names as a minimum, yet its shipped driver is three Vulkan minor versions short of the API the proposal maps to (see [native APIs](./native-apis.md)).

## Tooling and validation

- **The Khronos validation layer** runs in every readback test, and a test "fails on any message it reports" ([`triangle_readback.d`][triangle-readback-d]); spies wrap driver entry points and log what the canvas called (`ui-vulkan` [`testing.d`][uv-testing-d]).
- **Oracles independent of the implementation** ([ui-vulkan testing][uv-testing]): exact pixel sets from shared integer geometry, coverage against a 16×16 supersampled host integration (at most 16/255 per pixel and 2/255 mean on edges for rounded boxes), a fake device for the allocator, and the raylib canvas as a differential.
- **RenderDoc and labels**: `VK_EXT_debug_utils` labels for profiler scopes (`PRF12`), an in-process RenderDoc trigger (`--debug renderdoc-capture=N`, [`renderdoc.d`][renderdoc-d]), and a GPU timestamp profiler with calibrated timestamps ([`gpu_profiler.d`][gpu-profiler-d]).
- **Lavapipe determinism** is relied on: readback opt-in through `SPARKLES_VULKAN_READBACK=1`, and opted-in tests fail rather than skip when no driver is present.

## Overhead

No per-draw benchmark of the canvas exists. What is measured is end-to-end ([profiling spec][prf]): on headless Weston's Xwayland with RADV, 299 of 300 frames shown at 60 fps with 1.2 ms of process CPU a frame; on a Moto e13 (Mali), `end-frame` (the canvas's recording) at 2.2 ms a frame; on a Xiaomi Pad (Adreno), `app-draw` 3.2 ms. Structurally, the CPU cost per draw run is five commands plus at most one descriptor-set allocation and write per distinct image triple per frame; per operation it is an 80-byte record append. There is no hashing of state and no reference counting; lifetimes are scopes and per-slot retirement lists.

## API surface and ergonomics

- **No RHI surface to measure.** The canvas's public face is `isCanvas` (a D structural concept, [`TGT1`][backends]) plus `beginFrame`/`endFrame`/`releaseTargets`/`releaseCaches`; everything below is raw Vulkan through `sparkles:vulkan`.
- **The binding is ImportC on the real headers** ([`package.d`][vulkan-package-d]): layouts "cannot drift from the pinned headers", every entry point is a function pointer in a per-instance or per-device table "paired with the handle it was resolved from, so a second device cannot overwrite the first", `sType` is derived from the struct's name at compile time, and results are `Expected!(T, VkResult)`. This is the route the [ErupteD deep-dive][d-erupted] found "always current"; it also means any new Vulkan extension (descriptor heaps, device-address commands) is callable the day the pinned headers carry it.
- **Named arguments** make create-infos readable without a builder layer (`VkDescriptorSetLayoutBinding(binding: b, descriptorType: …)`).

---

## Requirements from current consumers

These are the requirements reported by the text-layout session, 2026-12-11, each checked against the code at the surveyed revision (and at #829's head where it adds the feature).

| #   | Requirement (as reported)                                                                                 | Verified against code                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              | Status                    |
| --- | --------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ------------------------- |
| R1  | **Glyph-run IR**: shaped glyph runs drawn without reshaping                                               | Not present on `main` or #829. Text reaches the canvas as codepoints; the canvas shapes and caches by key (`PreparedRuns!512`/`!256` on `main`, plus `flowRuns_` (`PreparedRuns!1024`) for flow faces on #829, keyed by face serial, ppem, coordinates and codepoints — [`prepared_runs.d`][prepared-runs-d]). A cache hit avoids reshaping, but there is no operation that takes glyph ids and positions.                                                                                                                                                                                                         | **gap**                   |
| R2  | Glyph atlas: incremental sub-rect uploads, staging-ring semantics; many small textured quads / instancing | Yes. The atlas reports written regions (`takeDirty`, [`glyph_atlas.d`][glyph-atlas-d]); `upload.d` stages them in the slot's arena and copies sub-rectangles; pages are append-only while in flight (`UVK30`); the arena is a per-slot ring reused after the slot's fence (`UVK28`, `VKM10`). Every glyph is one instance of an instanced strip.                                                                                                                                                                                                                                                                   | met                       |
| R3  | Images through a per-draw 2×2 linear map with analytic coverage (`UVK44`)                                 | _Pending #829_: `imageMappedPx`, coverage of the mapped box's edges within the testing tolerance, a 1/1024-pixel collapse threshold, samples clamped inside the source rectangle. Not on `main`.                                                                                                                                                                                                                                                                                                                                                                                                                   | pending #829              |
| R4  | Premultiplied RGBA16F + RGBA8 uploads, linear filtering                                                   | Linear sampler on `main` (`UVK24`, [`UVX8`][uv-decisions]); `main` uploads `R8G8B8A8_UNORM` and premultiplies in the shader. _Pending #829_: premultiplied uploads, `R16G16B16A16_SFLOAT` when a texel is translucent.                                                                                                                                                                                                                                                                                                                                                                                             | partly; rest pending #829 |
| R5  | Device-loss recovery with cheap stale-handle detection (generation)                                       | Recovery on `main` ([`RES20`][res], `UVK33`, `lossStorm`). The cheap check is _pending #829_ (`Canvas.generation()`). Inside the canvas, atlas pages and cached images already carry generations (`atlasGenerations_`, `CachedImage.generation`).                                                                                                                                                                                                                                                                                                                                                                  | met; API pending #829     |
| R6  | Swapchain readback (`TRANSFER_SRC`); sRGB and `UNORM` targets store the same thing                        | `TRANSFER_SRC` requested where the surface allows ([`swapchain.d`][swapchain-d]); the loupe needs transfers both ways (`UVK38`). `UVK7`: on an sRGB target the canvas decodes to linear "so an opaque pixel stores the same value as on a `UNORM` target"; #829 extends this to translucent image texels (revised `UVK24`).                                                                                                                                                                                                                                                                                        | met                       |
| R7  | Frame pacing (present-wait or FIFO)                                                                       | Present wait / wait2 and FIFO on `main` (see [Presentation](#presentation-and-device-lifecycle)); the `FramePacing` switch is _pending #829_.                                                                                                                                                                                                                                                                                                                                                                                                                                                                      | met; switch pending #829  |
| R8  | Platforms incl. lavapipe CI determinism                                                                   | Yes, with the Win32 native arm still refused (table above).                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        | met except Win32          |
| R9  | **Not needed now**: compute, bindless, ray tracing (2D workload)                                          | Consistent with the code: none is used.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | —                         |
| R10 | Shaders must fit the D→SPIR-V `shader-compile` pipeline pinned in `nix/shader-compile-pin.json`           | The pin exists and CI enforces agreement. Note the consequence for an RHI: its shader-facing features are bounded by `sparkles:shaders`' capability set (no storage buffers, descriptor arrays or `int64`; `Cap.bufferDeviceAddress` exists but no profile grants it), not by the driver. The compiler is further along than the vocabulary: `ldc2-vulkan` already lowers a compute kernel's `GlobalPointer!T` to a `PhysicalStorageBuffer64` pointer, but vertex and fragment stages cannot receive one through push constants, and a struct holding a pointer crashes the SPIR-V backend (probed December 2026). | constraint                |

---

## What a sparkles RHI must keep

- **The host/renderer seam.** The renderer records into a command buffer and a target it is handed; the host acquires, submits, presents and paces. An RHI that insists on owning the swapchain or the frame loop (as SDL_GPU's [`SDL_AcquireGPUSwapchainTexture`][sdl-gpu-page] flow or sokol's `sg_commit` do) collides with `sparkles:wsi`'s single event loop and per-platform pacing.
- **Scoped lifetimes and recoverable device loss.** Device-scoped objects as caches, rebuilt on a new device without the application noticing (`RES20`), plus cheap generation checks for stale handles.
- **A Vulkan 1.1 / SPIR-V 1.3 / synchronization1 path** for as long as the reference Android phone is a target — or an explicit decision to drop it.
- **The shader pipeline.** Whatever the RHI's binding model, its shader side has to be expressible in `sparkles:shaders` and emitted by the pinned `ldc2-vulkan`; a pointer-based [root-argument][c-root] model first needs physical-storage-buffer pointers in the graphics stages and in structs, and `int64`, in the dcompute fork and in the shader vocabulary. Compute kernels already get pointers from the fork; the gap is the graphics stages, pointer-holding structs and a profile that grants the capability.
- **The test oracles.** Readback on lavapipe under the validation layer, with host-evaluated D shader twins, is the strongest guarantee the stack has; an RHI must remain drivable headless and leave validation meaningful.

## Strengths

- One consumer, fully specified: every behaviour of the canvas has a requirement ID, a rationale and an oracle; device loss, surface loss, memory exhaustion and lost frames are all specified paths, not exceptions.
- The binding tracks the real headers through ImportC, so new Vulkan features are callable without a generator.
- Memory management already has the shape NGA argues for on the CPU side — a few large allocations, persistent mapping, a per-frame bump arena — just without GPU pointers.
- Explicit, minimal synchronization: the frame's structure is static enough that hand-written barriers are few and reviewed.
- Portability proven on real hardware across five window systems (four with the native arm), MoltenVK and pre-rotated Android.

## Weaknesses

- Not an abstraction: every resource, binding and barrier is raw Vulkan inside `ui-vulkan`; a second renderer (Skia Graphite, a 3D view, a compute pass) would re-implement pipelines, uploads and descriptor management.
- The binding model is per-draw descriptor sets with three fixed image slots; draw runs break on image changes, and the shader vocabulary cannot express descriptor arrays or buffer pointers to remove that.
- Synchronization1 and per-resource image barriers throughout, with layouts tracked by convention; no timeline semaphores, no second queue.
- Uploads always go through staging copies; no ReBAR/UMA path and no host image copy, even on desktop GPUs and Apple silicon where they would apply.
- Win32 lacks the native arm.
- No glyph-run operation: shaping and drawing are coupled in the canvas, which a text-layout engine with its own shaped runs (#829) has to work around with a cache.

## Key design decisions and trade-offs

| Decision                                                                           | Rationale                                                                                                               | Trade-off                                                                                                                                       |
| ---------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- |
| A native Vulkan canvas before Skia Graphite ([`UVX1`][uv-decisions])               | No Nix Skia build for Android; the terminal draws a narrow set of primitives; `vulkan-wsi` already presented everywhere | Rounded boxes, borders and shadows written by hand; no paths, gradients or general vector graphics                                              |
| Instanced quads with vertex inputs ([`UVX5`][uv-decisions])                        | The shader slice offered float vertex inputs and non-arrayed sampled images, nothing more                               | All record fields are floats; a draw call per image change; vertex pulling waits for a storage milestone                                        |
| Dynamic rendering where offered, a render pass elsewhere ([`UVX10`][uv-decisions]) | The reference phone has Vulkan 1.1.128 and neither dynamic rendering nor sync2                                          | Two recording paths and imageless-framebuffer plumbing; effects only on one                                                                     |
| Shaders in D with CPU twins ([`UVX4`][uv-decisions])                               | One definition, host-testable against supersampled oracles                                                              | The GPU feature set is the dcompute fork's: vertex + fragment, no storage buffers, no pointers, no compute stage for rendering                  |
| Sub-allocator shaped like `std.experimental.allocator` ([`UVX3`][uv-decisions])    | Composable with the repository's allocator vocabulary; bookkeeping in CPU memory                                        | Regions name a `VkDeviceMemory` + offset, not a GPU address; no aliasing, sparse or budgets                                                     |
| The canvas never presents (`UVK` §1)                                               | `sparkles:wsi` owns the loop and pacing per platform                                                                    | Every renderer needs a host that drives acquire/submit/present; the bridge's frame/swapchain logic is not reusable by an RHI that wants its own |
| Device-scoped objects are caches (`RES` §1)                                        | Device loss becomes a scope ending, recoverable without application involvement                                         | Every device-scoped object needs a re-derivation path from process-scoped state                                                                 |

## Sources

- Specifications: [`ui-vulkan` SPEC][uv-spec], [decisions][uv-decisions], [testing][uv-testing]; [`vulkan` memory][vkm]; [`shaders` SPEC][shaders-spec]; [window-system integration][wsi-spec]; [`ui-app` resilience][res]; [`ui` backends][backends]; [profiling][prf].
- Code: [`sparkles:vulkan` `package.d`][vulkan-package-d], [`memory.d`][memory-d]; [`frame.d`][frame-d], [`swapchain.d`][swapchain-d], [`present_timing.d`][present-timing-d], [`display_timing.d`][display-timing-d], [`gpu_profiler.d`][gpu-profiler-d], [`renderdoc.d`][renderdoc-d], [`triangle_readback.d`][triangle-readback-d]; [`canvas.d`][canvas-d], [`painter.d`][painter-d], [`pipelines.d`][pipelines-d], [`upload.d`][upload-d], [`resources.d`][resources-d], [`frame_buffers.d`][frame-buffers-d], [`glyph_atlas.d`][glyph-atlas-d], [`prepared_runs.d`][prepared-runs-d], [`raster_batch.d`][raster-batch-d], [`shading.d`][shading-d], [`canvas_fragment.d`][canvas-fragment-d], [`spirv_interface.d`][spirv-interface-d], [`effect_chain.d`][effect-chain-d], [`testing.d`][uv-testing-d]; [`capabilities.d`][capabilities-d]; [`native_loop.d`][native-loop], [`lifecycle.d`][lifecycle-d]; [`libs/ui-vulkan/dub.sdl`][ui-vulkan-dub]; [`nix/shader-compile-pin.json`][shader-pin].
- Pending work: pull request [#829][pr829] at `dd228e83c6e59f6ecdb396fd3a81c7e6c290b471` (`UVK44`, revised `UVK18`/`UVK24`, `Canvas.generation()`, `FramePacing`, `libs/text-layout`).
- Related research: [ErupteD and the D landscape][d-erupted], [dcompute and `sparkles:shaders`][dcompute], [D landscape for RHIs](./d-landscape.md), [native APIs](./native-apis.md), [concepts](./concepts.md).

<!-- References -->

[tiers]: ./concepts.md#abstraction-tiers
[c-bda]: ./concepts.md#gpu-pointers-buffer-device-address
[c-binding]: ./concepts.md#binding-models
[c-root]: ./concepts.md#root-arguments
[c-pso]: ./concepts.md#pipeline-state-objects-and-the-pso-explosion
[c-layouts]: ./concepts.md#image-layouts
[c-tracking]: ./concepts.md#automatic-state-tracking
[c-graph]: ./concepts.md#render-graphs
[c-timeline]: ./concepts.md#timeline-semaphores
[c-transient]: ./concepts.md#transient-command-buffers
[c-upload]: ./concepts.md#upload-paths-rebar-uma-staging
[c-baseline]: ./concepts.md#hardware-baseline
[sdl-gpu-page]: ./sdl-gpu.md
[pkg-vulkan]: ../../../libs/vulkan/src/sparkles/vulkan/package.d
[vulkan-package-d]: ../../../libs/vulkan/src/sparkles/vulkan/package.d
[memory-d]: ../../../libs/vulkan/src/sparkles/vulkan/memory.d
[pkg-vulkan-wsi]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/device.d
[frame-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/frame.d
[swapchain-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/swapchain.d
[present-timing-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/present_timing.d
[display-timing-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/display_timing.d
[gpu-profiler-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/gpu_profiler.d
[renderdoc-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/renderdoc.d
[triangle-readback-d]: ../../../libs/vulkan-wsi/src/sparkles/vulkan_wsi/triangle_readback.d
[pkg-wsi]: ../../../libs/wsi/src/sparkles/wsi/loop.d
[pkg-ui-vulkan]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/package.d
[canvas-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/canvas.d
[painter-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/painter.d
[pipelines-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/pipelines.d
[upload-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/upload.d
[resources-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/resources.d
[frame-buffers-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/frame_buffers.d
[glyph-atlas-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/glyph_atlas.d
[prepared-runs-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/prepared_runs.d
[raster-batch-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/raster_batch.d
[shading-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/shading.d
[canvas-fragment-d]: ../../../libs/ui-vulkan/shaders/sparkles/ui_vulkan/canvas_fragment.d
[spirv-interface-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/spirv_interface.d
[effect-chain-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/effect_chain.d
[uv-testing-d]: ../../../libs/ui-vulkan/src/sparkles/ui_vulkan/testing.d
[ui-vulkan-dub]: ../../../libs/ui-vulkan/dub.sdl
[pkg-shaders]: ../../../libs/shaders/src/sparkles/shaders/package.d
[capabilities-d]: ../../../libs/shaders/src/sparkles/shaders/capabilities.d
[pkg-shader-compile]: ../../../apps/shader-compile/src/app.d
[shader-pin]: ../../../nix/shader-compile-pin.json
[native-loop]: ../../../libs/ui-app/src/sparkles/ui_app/native_loop.d
[lifecycle-d]: ../../../libs/ui-app/src/sparkles/ui_app/lifecycle.d
[packages]: ../../guidelines/packages.md
[agents]: ../../guidelines/AGENTS.md#pitfalls-checklist
[uv-spec]: ../../specs/ui-vulkan/SPEC.md
[uv-decisions]: ../../specs/ui-vulkan/decisions.md
[uv-testing]: ../../specs/ui-vulkan/testing.md
[vkm]: ../../specs/vulkan/memory.md
[shaders-spec]: ../../specs/shaders/SPEC.md
[wsi-spec]: ../../specs/window-system-integration/SPEC.md
[res]: ../../specs/ui-app/resilience.md
[backends]: ../../specs/ui/backends.md
[prf]: ../../specs/profiling/SPEC.md
[docs-ui-vulkan]: ../../libs/ui-vulkan/how-to/run-on-macos.md
[run-on-macos]: ../../libs/ui-vulkan/how-to/run-on-macos.md
[docs-wsi]: ../../libs/wsi/index.md
[docs-shaders]: ../../libs/shaders/index.md
[d-erupted]: ../vulkan/d-erupted.md
[dcompute]: ../shading-languages/dcompute.md
[pr829]: https://github.com/PetarKirov/sparkles/pull/829
