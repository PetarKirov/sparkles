# RHI prototypes

Prototypes that test, by running code, the design the [RHI research](../index.md)
recommends: a from-scratch D RHI in the shape of Sebastian Aaltonen's
[No Graphics API](../no-graphics-api/index.md) (GPU pointers, a global texture
heap, one root pointer per draw, stage-mask barriers, timelines). Each prototype
answers one question, and its README states the question, what was built, what
was measured and the answer. The spec in `docs/specs/rhi/` is written after
them, from their evidence.

## The plan

Agreed with the owner on December 12–13, 2026.

**Goal.** The best API we can build on the newest hardware, OS and API versions
(Vulkan 1.4 with descriptor heaps and device-address commands, Metal 4). We
decide whether and how to support older devices (the Adreno 660 on Vulkan 1.1,
MoltenVK) only after we have working prototypes and have iterated on them a few
times. So there is no baseline tier for now.

**Layering.** The RHI sits strictly below the UI seam (`isCanvas` and `DrawOp`,
see [the seam survey](../../ui-backend-seam/index.md)) and knows nothing about
UI. GPU painters become its clients. The terminal and raylib targets never touch
it. This effort owns only the GPU-facing half of the seam. The seam redesign and
the glyph-run IR belong to their own efforts.

| #   | Prototype                                                                          | Question it answers                                                        |
| --- | ---------------------------------------------------------------------------------- | -------------------------------------------------------------------------- |
| P1  | [Faithful D port](./p1-nga-port/) of NoGraphicsAPI's API, Vulkan backend           | Does the model work end to end in D, and what does a draw cost on the CPU? |
| P2  | [GPU painter](./p2-painter/) replaying recorded canvas frames                      | Does it hold up on sparkles' own workloads?                                |
| P3  | [Stage-mask barriers and GPU-memory counters](./p3-sync/) under validation         | Is the simplified sync model correct, and what does it lose?               |
| P4a | [KosmicKrisp assessment](./p4a-kosmickrisp/), heap emulated by descriptor indexing | How far does Vulkan-on-Metal get us, and at what cost?                     |
| P4  | [Native Metal 4 backend](./p4-metal/) for P1–P2                                    | Does the API survive a second backend unchanged?                           |
| P5  | [D shaders with GPU pointers](./p5-d-shaders/) (LDC/LLVM SPIR-V fork)              | Can D replace Slang as the shader language?                                |
| P6  | [Swapchain, presentation and device loss](./p6-present/) in this model             | The parts the blog post leaves out                                         |
| P7  | [Range allocators](./p7-range-alloc/) for heaps, textures and descriptor slots     | Can Phobos-shaped allocators manage space they never touch, and fix P2?    |
| P8  | [Counter-bound fences](./p8-counter-bound/) as a litmus test                       | Does RHB18's fenced bound ever lose a healthy device on Arm?               |
| P9  | [A Metal 4 presenter](./p9-metal-present/) over `CAMetalLayer`                     | How much of the presentation contract survives on Metal (Q8)?              |

P5 runs alongside the others from the start, because it is the longest task.
After P1–P6 come the D-specific improvements over the faithful baseline: typed
GPU pointers, one struct shared by CPU and shader code, and capability checks by
introspection. Each is measured against P1.

**P1's baselines.** Two, on the same machines:

- **The C++ original, [`sebbbi/NoGraphicsAPI`][nga-repo] at `ffd9f2ab`.** Shows
  whether the D port costs anything.
- **Today's `sparkles:ui-vulkan` canvas, at an equivalent draw count.** Shows
  whether the model is cheaper than what sparkles ships.

The metrics are CPU time per draw and per frame. The validation layers must
report nothing.

**P2's workloads** are frames recorded from `apps/text-demos`,
`libs/terminal-view`, `sparkles:ui`, `apps/text-lab`, `libs/source-view` and
`sparkles:font`. Each frame is replayed and compared pixel by pixel against
today's `ui-vulkan` canvas. Replaying recordings keeps P2 off the libraries that
are frozen while [#829](https://github.com/PetarKirov/sparkles/pull/829) is
open. P2 starts on today's `DrawOp` stream and moves to the new seam once that
design settles.

**A co-designed consumer.** The GPU path of `sparkles:image` (the A2 prototype
in `docs/research/images/core-design/`) is ported after P2. Its requirements go
into the spec, and our findings go back into its design:

- chaining decode, compute and present on the GPU with no host waits;
- a cancel point per pass or submission that joins and never forgets: a
  submission must not outlive the views it reads;
- device loss reported as an error value on a `@nogc nothrow` path;
- importing caller memory without a copy.

## Toolchain and machines

| What                 | Choice                                                                                                                                                                                                                                             |
| -------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Shaders              | [Slang](https://shader-slang.org/) 2026.20 (in the dev shell's `devPackages`) until P5 lands D shaders                                                                                                                                             |
| Linux driver         | Mesa 26.2.5 from the repository's pinned nixpkgs: RADV and lavapipe. Each prototype selects it with `VK_DRIVER_FILES`, because the hosts' system Mesa (25.2.6) has none of `descriptor_heap`, `device_address_commands`, `shader_untyped_pointers` |
| Development GPU      | AMD RX 9070 XT (RDNA 4), the local workstation. pc2-local's RX Vega lacks only `unified_image_layouts`                                                                                                                                             |
| CI and headless runs | lavapipe, which exposes every extension listed above                                                                                                                                                                                               |
| macOS                | `mac-local`: Apple M4 Max, macOS 27.2, Xcode 27.2 with the Metal toolchain. KosmicKrisp (Mesa 26.2.5) has no descriptor heap but has untyped pointers and unified layouts; MoltenVK 1.4.2 has neither                                              |
| Validation           | Every prototype runs clean under the Khronos validation layers, with synchronization validation and GPU-assisted validation, on RADV and on lavapipe. P3 recommends an RHI debug mode over a layer of our own                                      |

## Delivery

All of this work stays on a local branch until the research is complete, then
lands as one pull request. That PR also carries the housekeeping found along the
way: the stale `docs/research/vulkan/cpp-nvrhi.md` and `d-erupted.md`, the
compute-pointer claim in [`sparkles-baseline.md`](../sparkles-baseline.md), and
the Win32 line in `AGENTS.md`. P5's toolchain patches follow the fork's own
upstreaming process.

## Findings so far

- **The C++ original runs headless on Linux.** Built with the pinned nixpkgs'
  clang, CMake, Slang and Vulkan headers 1.4.363, its 37 CTest tests pass on
  RADV (RX 9070 XT) and on lavapipe from Mesa 26.2.5. The 8 or 9 skipped tests
  need more queue families than the driver exposes. The README only promises
  Win32 and Apple, but the headless path needs neither. This is P1's first
  baseline, and its precompiled test shaders let the D port run the very same
  SPIR-V.

- **P1: the model works in D and costs what C++ costs.** The [D port](./p1-nga-port/)
  passes the original's ported tests on RADV and lavapipe, and a draw records
  in 50–60 ns on the CPU in either language; the driver takes about 90 % of
  that.
- **Batched, it is about 25× cheaper on the CPU than today's canvas.** One
  instanced draw whose instance records the CPU writes straight into
  GPU-visible memory costs 1–3 ns per quad to record, against 26–36 ns on the
  [`ui-vulkan` canvas](./p1-canvas-baseline/), and a third of its GPU time at
  100 000 quads on RADV. One root per draw is the slow way to use the API on
  RADV, which re-emits push data on every draw.
- **P2: on sparkles' own frames the model is exact.** A [painter on the
  RHI](./p2-painter/) draws frames recorded from ui-gallery, the terminal,
  text-demos, text-lab and hue. They are replayed without the applications
  through an opt-in recorder in `sparkles:ui-vulkan`. Every frame, 178 per
  driver, is pixel-identical to today's canvas on RADV and on lavapipe, but
  for a debug loupe the RHI cannot blit and one pixel off by one.
- **The cost of these frames lies above the seam.** Turning calls into quad
  records (styles, shaping, glyph lookup) is 85–97 % of the canvas's CPU time
  per frame. The GPU-facing half costs 3–18 µs on either API on RADV, and
  the RHI's is 2–10× cheaper on lavapipe. GPU time matches within about
  10 %, except text-heavy frames on RADV (12–27 % slower, six vertices per
  quad being the suspect).
- **The painter needed what P1's API leaves out**: a texture allocator and a
  descriptor-slot allocator that retire at a timeline point, blend constants
  or a second PSO, quad topology, and a blit. The canvas's text and batching
  half is not a library, so the painter could only take the canvas's frames
  through a tap below it. That is a finding for the seam redesign.
- **Synchronization validation cannot see address commands.** It reports a
  missing barrier before `vkCmdCopyImageToBuffer2` but not before
  `vkCmdCopyImageToMemoryKHR`, and every copy, index bind and indirect draw in
  this model is an address command. A clean validation run therefore proves
  little for P3, which needs its own oracle.
- **P3: the sync model is sufficient; checking it needs the RHI.** Eighteen
  hazard scenarios all work with resource-free barriers, timelines and
  `GENERAL` layouts. A [validation twin](./p3-sync/) that lowers address
  commands to classic ones lets syncval see 2 of 25 broken variants (the
  command-to-command ones). RADV corrupts 14, lavapipe 5. A 336-line hazard
  tracker over address ranges, given each shader's accesses, catches all 25.
  The recommendation is an RHI debug mode fed by typed roots, not a Vulkan
  layer of our own. On RDNA 4, `GENERAL` layouts cost nothing. A global
  barrier costs overlap that a `VkEvent` split barrier barely recovers (4.77
  → 4.56 ms) and a second queue mostly does (3.05 ms).

- **P4: the API survives Metal 4 unchanged.** A [Metal backend](./p4-metal/)
  ported from the original's `NoGraphicsAPIMetal.mm` implements `api.d` as
  it stands. P1's tests pass on an M4 Max but for a render-pass timestamp
  check that the C++ original fails the same way: the driver leaves one
  entry unwritten. A draw records in 130–150 ns in D and in C++ alike, 2.5
  times RADV, almost all of it inside Apple's driver. P2's painter draws 166
  of 178 frames pixel-identical to the canvas on MoltenVK on the same GPU;
  eight differ by 1 of 255 in at most five pixels, and four lack the loupe.
  Validation reports nothing. Seventeen clauses do not map one to one. Most
  are rules the C++ header already states only because of Metal (64 live
  GPU heaps, rebinding compute PSOs after a render pass), and P1's docs
  dropped them. The spec must state them for every backend.
- **P4a: Vulkan on Metal runs the model, at a per-draw price.** With the
  descriptor heaps [emulated by one descriptor-indexing set](./p4a-kosmickrisp/)
  and the root as a push constant, P1's tests and all 178 of P2's frames pass
  on KosmicKrisp (Mesa 26.2.5) on an M4 Max, without changing the API. The
  emulation adds nothing per draw. KosmicKrisp copies a 2.1 KB root table on
  every root push, though, so a draw costs about 400 ns of CPU, against
  125 ns on MoltenVK and 57 ns on RADV. Batched, it is 0.7 ns per quad.
  Timestamps inside render passes read back as zero, a KosmicKrisp bug.
  It is a fallback and test target for macOS, not the backend.

- **P5: D can replace Slang for buffers.** With three local fork changes (a
  `RootBlock!T` in LDC, and the pointee of a struct's pointer and 32-bit
  pointer indices in LLVM's SPIR-V backend), [D shaders](./p5-d-shaders/)
  equivalent to P1's bench quad, instanced quad and `root_data` kernel bind
  exactly as Slang's, need the same two capabilities, pass P1's readback
  checks on RADV and lavapipe, and take the same GPU time. Textures through
  the descriptor heap remain (1–2 weeks of LLVM work).
- **P6: presentation is a layer beside the device, and loss is a value.** A
  [presenter](./p6-present/) attaches a `sparkles:wsi` window to a device made
  able to present, on `sparkles:vulkan-wsi`'s swapchain. The original's
  policy cannot present on Wayland, where the surface has no size of its own.
  Swapchain images are ordinary `RenderView`s and `Texture`s. The binary
  semaphores stay inside the presenter, joined to the application's own
  timeline-signalled submission, and old swapchains retire by present fences
  without waiting for frames in flight. On Xvfb, on Weston and on headless
  Weston fed by the RX 9070 XT, 2,932 frames read back from the swapchain
  were all exact, and every finished run's last frame matched the
  compositor's screen (FIFO stalls on Weston; mailbox does not).
  Device loss comes back as `deviceLost` from submit, waits, acquire and
  present; rebuilding everything took 17–19 ms, and the next frame was on
  screen 20–27 ms after the loss.
- **A cancel joins at submission granularity.** A join costs 2 µs once the
  work is done. A 50 ms submission joins after whatever is left of it. The
  same work in submissions of about 1 ms joins in a median of 2.08 ms (at
  most 2.15 ms) on RADV, for 5 % more time. A cancel word polled by the shader works on lavapipe but never
  reached the shader on RADV, because the model's CPU-visible memory is
  ReBAR VRAM, which the GPU caches.

- **P7: Phobos-shaped allocators manage space they never touch, and fix
  P2's leaks.** [Range allocators](./p7-range-alloc/) hand out an `Extent`
  (an offset and a length, in bytes or slots) instead of `void[]`, so the
  managed space cannot be dereferenced, by construction. Their books are
  kept in host memory from a Phobos allocator. The building blocks are a bump
  range, an out-of-band bitmap and the C++ utility's offset allocator. The
  last places all 1.27 M allocations of four traces exactly where the C++
  original does, but at 1.4–2.4 times its time per operation. A second
  round measured why (a hash lookup per free, bounds checks) and built
  `TlsfHeap`: the C++ bins, but nodes only for free ranges and a table of
  free-range boundaries per granule, so a free needs the extent alone, with
  no tag. It places exactly as the C++ allocator does and, net of each
  benchmark's own replay loop (a third round made the two loops do the same
  work), runs 6.2–10.8 % fewer instructions per operation than the C++
  allocator on all four traces in less time (the run of December 17, after
  every pass of review fixes). Its books are a pool of 16-byte nodes, one
  per possible free range (`maxAllocations + 1`, rounded up to a power of
  two), and a table of 4 bytes per granule, also rounded up: 288 bytes per
  KiB for the 16-byte-granule `roots` heap, most of it the node pool, and
  less than the C++ allocator's for textures and slots. New combinators
  retire at timeline points (`Retiring`), make an extent a
  texture, a pointer or a slot (`Bound`), and recycle per-frame arenas
  (`FrameRing`). Under P2's painter, with textures in `TlsfHeap`, every
  frame stays identical on lavapipe and RADV, and repeating a recording no
  longer grows the texture heap. The allocators become a small
  `sparkles:range-alloc` package (the owner's decision), which
  `libs/vulkan`'s `DeviceMemory` could be rebuilt on.
- **P8: the counter bound needs the reader's fence on Arm.** Written over
  `base.sync`'s platform policy with a fence member added, [RHB18's
  bound](./p8-counter-bound/) never marked a healthy device lost with
  RHI-D87's two fences, in 1.2–5.0 billion checked reads on x86-64 and on
  an M4 Max under macOS and Linux. Without the reader's acquire fence it did,
  180 and 707 times in about a billion reads on the two Arm systems (2,339
  and 2,423 without either fence); the weakened bound failed in its first
  round there and passed on x86-64. The writer's fence was never needed in
  practice. `base.sync`'s platform needs a fence member for the RHI.
- **P9: the presentation contract survives on Metal 4, without a swapchain.**
  [The presenter](./p9-metal-present/) keeps the lease and the two outcomes.
  A resize retires nothing and a discard submits nothing. A drawable that was
  submitted but not presented must be kept until its submission is observed
  complete: released early, the layer handed out its texture again while the
  GPU still wrote it, and no validation layer said so. `nextDrawable` has no
  timeout of its own choosing, so a helper thread makes the call. The Mac's screen was
  locked throughout, so the pool's documented bound, pacing and anything on a
  visible window are unanswered.

<!-- References -->

[nga-repo]: https://github.com/sebbbi/NoGraphicsAPI/tree/ffd9f2ab6b7442dcfbe0cb0051d84d0edb078d89
