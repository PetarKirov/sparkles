# P3: the synchronization model under validation and on hardware

Prototype P3 of the [RHI prototypes](../README.md). It takes the
synchronization model of [P1's D port](../p1-nga-port/) of NoGraphicsAPI
(resource-free stage and access barriers, timeline semaphores, every image
in `GENERAL`; see [the implementation page](../../no-graphics-api/implementation.md#synchronization))
and asks two things of it. Does it express every hazard a renderer meets? And
how do we check a program against it, when synchronization validation cannot
see the device-address commands the model is built on?

**The question:** is the "No Graphics API" synchronization model correct and
sufficient, what does it lose, and how do we check it when the standard tool
cannot see it?

## The answer in brief

- **The model is sufficient for every hazard in the corpus.** Eighteen
  producer/consumer scenarios cover compute through GPU memory, indirect
  arguments, indices, vertex pulling, render→sample, render→copy,
  render→render, copy→sample, copy→copy, CPU writes, readback, descriptor
  slots, texture aliasing, timelines on one queue and across queues. Each is
  written with the barrier or timeline wait the API's contract names, and
  each is correct on RADV (200 iterations) and lavapipe (50), checked by
  readback every iteration. No scenario needed a resource in a barrier or a
  layout other than `GENERAL`.
- **Synchronization validation does not check this model, even with a
  validation twin.** The twin (`NGA_CLASSIC_COMMANDS=1`) lowers copies, index
  binds and indirect arguments to classic `VkBuffer` commands, as the
  original's `BufferAddressMap` fallback does. It makes the P1 probe's hazard
  visible, and P1's tests run clean under it with synchronization validation
  and GPU-AV on RADV and lavapipe (only the two deliberate probes report).
  But of 25 broken variants it reports **2**:
  render→copy and copy→copy, the only ones whose producer and consumer are
  both commands. In address mode it reports **0**. Every hazard that has a
  shader at either end goes through a GPU pointer or the descriptor heap,
  and the layer tracks neither. Nor does it see the CPU against in-flight work.
- **Hardware testing catches what hardware does, not what is wrong.** RADV
  corrupted 14 of the 25 broken variants in every iteration (or 178 of 200).
  The other 11 never failed in 200 iterations: all five weakened barriers
  (compute→compute before an indirect read, compute→fragment before a vertex
  read, …), a missing host barrier, both aliasing mistakes, two submissions
  on one queue with no wait, copy→copy, and render→render. lavapipe, which
  runs one command at a time, corrupted only 5 of 24: three races against
  the CPU and render→sample/copy (its rasterizer defers work).
- **A tracker over address ranges catches all 25 and reports nothing on the
  correct variants.** `src/tracker.d` (336 lines) models syncval's rules for
  this API. It replays each command buffer at submission, checks the CPU
  against the timeline points it has waited for, and applies the aliasing
  rule. It needs one thing the backend does not have: what each shader
  reads and writes. The harness declares that here, from the root. A sparkles
  RHI can derive it from typed GPU pointers in the root struct.
- **What global barriers lose is overlap, and a split barrier recovers little
  of it on RADV.** A barrier that must follow a short producer A but also
  sits after an unrelated long pass B made the consumer wait for B: 4.77 ms
  against 2.63 ms without the barrier (and 5.60 ms for fully serial). A
  `VkEvent` split barrier (the blog's `gpuSignalAfter`/`gpuWaitBefore`,
  emulated) got 4.56 ms. Moving B to the compute queue with a timeline got
  3.05 ms. One barrier costs 1.1 µs between tiny dispatches, an event pair
  1.5 µs, a dependent submission 35 µs.
- **`GENERAL` layouts cost nothing on RDNA 4**, with or without
  `VK_KHR_unified_image_layouts`. Render and sample times of a 4096² target
  match optimal layouts within 2 %, and compressible content samples about a quarter
  faster in both (0.17 against 0.23 ms), so compression survives `GENERAL`.
- **Recommendation: an RHI debug mode, not a Vulkan layer of our own; keep
  the twin for its narrow case.** Build the tracker into the RHI behind a
  debug switch, with typed roots supplying the shader accesses, and run the
  corpus in CI on lavapipe. File the syncval issue drafted below for the
  command half. Details in [the validation question](#the-validation-question).

## What was built

| File                 | Lines | What                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| -------------------- | ----: | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| P1's backend (diff)  |  +311 | **The validation twin.** `BufferAddressMap` ported from `src/BufferAddressMap.hpp` (a sorted table of GPU heaps behind a sequence lock) and a classic-command branch in `bindIndices`, `drawIndirect`, `drawIndexedIndirect`, `dispatchIndirect`, `copyMemory`, `copyMemoryToTexture` and `copyTextureToMemory`, selected per device by `NGA_CLASSIC_COMMANDS=1`. Also: validation messages counted by kind, `NGA_NO_UNIFIED_IMAGE_LAYOUTS=1`. |
| `src/scenarios.d`    |   402 | The hazard corpus: 18 scenarios, each a `correct` variant and one or more broken ones (`none`, `weak`, `nowait`, `nohostbarrier`, `nobarrier`, `noinit`).                                                                                                                                                                                                                                                                                      |
| `src/harness.d`      |   498 | Device, queues, PSOs, buffers and textures shared by the scenarios. Tracked forms of the API's commands. `fetch`, which reads results with streaming loads (see [surprises](#what-was-surprising)).                                                                                                                                                                                                                                            |
| `src/tracker.d`      |   336 | The RHI debug-mode prototype: a hazard tracker over address ranges (below).                                                                                                                                                                                                                                                                                                                                                                    |
| `src/measure.d`      |   424 | Barrier placement, the cost of one synchronization point, and image layouts, timed with GPU timestamps. Events, image barriers and optimal-layout descriptors in raw Vulkan.                                                                                                                                                                                                                                                                   |
| `src/app.d`          |   110 | `p3-sync corpus` and `p3-sync measure`.                                                                                                                                                                                                                                                                                                                                                                                                        |
| `shaders/p3.slang`   |   103 | Fill, copy, mark and sample compute shaders, a marking and pulling vertex shader, a full-screen colour pass. Each delays before its memory access, so a missing barrier has a window, and every value depends on the iteration.                                                                                                                                                                                                                |
| `run.sh`, `results/` |       | Build and run on RADV or lavapipe, with or without validation, twin or address mode. Raw output of every run.                                                                                                                                                                                                                                                                                                                                  |

Every scenario's result is checked against the value its producer wrote in
the same iteration. Seeds and counts come from a counter shared by all
iterations of all scenarios, so a consumer that reads stale memory always
sees a different value. Consumers of RAW scenarios walk their data backwards,
so their first workgroups read what the producer's last workgroups write. GPUs
dispatch workgroups in order, so a forward walk mostly reads data whose
producer finished long ago, and hides the race: `compute-raw none` failed 0 of
200 times walking forwards and 178 of 200 walking backwards.

## How to run

From this directory, in the repository's dev shell (P1's `VK_DRIVER_FILES`
rule applies: the host's Mesa lacks the extensions):

```bash
./run.sh radv p1-twin                    # P1's tests, twin mode, syncval + GPU-AV
./run.sh radv corpus-syncval address 3   # the corpus under syncval, address commands
./run.sh radv corpus-syncval twin 3      # … and with the validation twin
./run.sh radv corpus-stress 200          # no layer: does the hardware corrupt?
./run.sh lvp corpus-stress 50            # lavapipe
./run.sh radv measure placement 30       # also: overhead, layouts
NGA_NO_UNIFIED_IMAGE_LAYOUTS=1 ./run.sh radv measure layouts 30
P3_TRACK_VERBOSE=1 ./build/p3-sync-corpus corpus --only alias   # the tracker's messages
shaders/build.sh                         # slangc 2026.20 + spirv-val
```

`corpus` prints, per scenario and variant: iterations, iterations with a wrong
result, synchronization-validation messages (`sync`), other validation
messages (`other`), and the tracker's reports (`rhi`). It exits non-zero if
a `correct` variant ever comes out wrong.

## The hazard table

RADV is the RX 9070 XT, lavapipe is from the same Mesa 26.2.5, and the layer
is Khronos 1.4.363. "syncval" columns: does synchronization validation report
the broken variant (3 iterations each). Address mode and twin are identical on
RADV and lavapipe. "Wrong": iterations whose result was wrong, without any
layer. Every `correct` variant came out right in every run, and no layer or
tracker message was reported for any of them (`results/`).

| Scenario: the contract                                                                           | Broken variant                | syncval, address | syncval, twin | RHI tracker | RADV wrong | lavapipe wrong |
| ------------------------------------------------------------------------------------------------ | ----------------------------- | :--------------: | :-----------: | :---------: | ---------: | -------------: |
| compute RAW through a GPU heap: `barrier(compute, shaderWrite, compute, shaderRead)`             | none                          |        no        |      no       |     yes     |    178/200 |           0/50 |
| compute WAR (late reader, then a writer)                                                         | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
| compute WAW                                                                                      | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
| dispatch arguments: `barrier(compute, shaderWrite, indirect, indirectRead)`                      | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
|                                                                                                  | weak: `→ compute, shaderRead` |        no        |      no       |     yes     |      0/200 |           0/50 |
| draw arguments: the same                                                                         | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
|                                                                                                  | weak: `→ compute, shaderRead` |        no        |      no       |     yes     |      0/200 |           0/50 |
| indices: `barrier(compute, shaderWrite, indexInput, indexRead)`                                  | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
|                                                                                                  | weak: `→ compute, shaderRead` |        no        |      no       |     yes     |      0/200 |           0/50 |
| vertex-pulled data: `barrier(compute, shaderWrite, vertex, shaderRead)`                          | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
|                                                                                                  | weak: `→ fragment`            |        no        |      no       |     yes     |      0/200 |           0/50 |
| render → sample: `barrier(colorOutput, colorWrite, compute, shaderRead)`                         | none                          |        no        |      no       |     yes     |    200/200 |          50/50 |
|                                                                                                  | weak: `→ fragment`            |        no        |      no       |     yes     |      0/200 |           0/50 |
| render → copy: `barrier(colorOutput, colorWrite, transfer, transferRead)`                        | none                          |        no        |    **yes**    |     yes     |    200/200 |          50/50 |
| render → render (load): `barrier(colorOutput, colorWrite, colorOutput, colorRead \| colorWrite)` | none                          |        no        |      no       |     yes     |      0/200 |           0/50 |
| copy → sample: `barrier(transfer, transferWrite, compute, shaderRead)`                           | none                          |        no        |      no       |     yes     |    200/200 |           0/50 |
| copy → copy: `barrier(transfer, transferWrite, transfer, transferRead)`                          | none                          |        no        |    **yes**    |     yes     |      0/200 |           0/50 |
| CPU overwrites what a submission reads: wait for its timeline point first                        | none                          |        no        |      no       |     yes     |    200/200 |          50/50 |
| readback: `barrier(…, host, hostRead)`, then wait                                                | no wait                       |        no        |      no       |     yes     |    200/200 |          50/50 |
|                                                                                                  | no host barrier               |        no        |      no       |     yes     |      0/200 |           0/50 |
| descriptor slot rewritten by the CPU: wait first                                                 | none                          |        no        |      no       |     yes     |    200/200 |          50/50 |
| texture B aliases A: barrier on A's writes, then `initializeTexture(B)`                          | no barrier                    |        no        |      no       |     yes     |      0/200 |           0/50 |
|                                                                                                  | no `initializeTexture`        |        no        |      no       |     yes     |      0/200 |           0/50 |
| submission 2 reads submission 1, same queue: timeline wait                                       | none                          |        no        |      no       |     yes     |      0/200 |           0/50 |
| compute queue → general queue: timeline wait                                                     | none                          |        no        |      no       |     yes     |    200/200 |  n/a (1 queue) |
| **broken variants caught**                                                                       | of 25                         |      **0**       |     **2**     |   **25**    |     **14** |    **5** of 24 |

Notes on the rows:

- **render → render is silent in syncval in both modes**, although it is two
  dynamic-rendering instances on one attachment with no barrier, and a load
  op is a read. RADV and lavapipe give the right result anyway: colour
  writes to one attachment stay in order. This was not investigated further.
  It is the only command-only hazard the twin misses.
- **The aliasing rows are invisible to every layer setting.** The
  `nobarrier` variant still has `initializeTexture`'s own barrier, which
  orders all prior commands but makes no write available. `noinit` breaks the
  API's rule, not Vulkan's: the second texture is already in `GENERAL`, so
  core validation has nothing to check. Neither corrupted on RDNA 4, which
  keeps compression metadata coherent in hardware. On older RADV hardware,
  or with DCC on other GPUs, these are the rows to retest.
- **copy → copy with no barrier failed once** (1 of 2 iterations) in an early
  twin-mode run, with the classic `vkCmdCopyBuffer2`, and never in 200
  iterations of address mode.
- A timeline wait between two submissions on one queue is needed by the
  contract, and RADV never showed the race: it ends each submission with a
  wait for idle. Cross-queue, the same mistake corrupts every time.

## What the model loses

RX 9070 XT, RADV, GPU timestamps, the median of 30 rounds after a warm-up
(`results/measure-radv.txt`).

### A global barrier serializes independent work

Pass A (16 workgroups, about 1 ms) produces what C (as long) consumes. Pass B
(16 workgroups, four times as long) is independent of both. One queue cannot
let C wait for A alone with a global barrier: wherever B goes, the barrier
either waits for B or makes B wait.

| Variant                                                      | GPU ms | vs serial |
| ------------------------------------------------------------ | -----: | --------: |
| serial: A, barrier, B, barrier, C                            |   5.60 |      100% |
| A, B, barrier, C (the best placement of a global barrier)    |   4.77 |       85% |
| split barrier: A, `vkCmdSetEvent2`, B, `vkCmdWaitEvents2`, C |   4.56 |       82% |
| B on the compute queue, joined by a timeline                 |   3.05 |       54% |
| A, B, C with no barrier (wrong; the lower bound)             |   2.63 |       47% |

A split barrier is the blog's `gpuSignalAfter`/`gpuWaitBefore` with a
`VkEvent` for the counter. It should let C start after A while B runs, but on
RADV it saves only 0.2 ms. A second queue recovers almost all of the overlap,
and the model already has that: queues and timelines. Per-resource barriers
would not help: a Vulkan buffer or image barrier still waits for the whole
source stage on the queue.

### What one synchronization point costs

200 one-workgroup dispatches, each depending on the previous one:

| Between each pair                                         | GPU ms | µs per sync |
| --------------------------------------------------------- | -----: | ----------: |
| nothing (wrong; the baseline)                             |  0.004 |           — |
| `barrier(compute, shaderWrite, compute, shaderRead)`      |  0.220 |        1.08 |
| an event pair (set after, wait before)                    |  0.297 |        1.47 |
| a submission waiting on the previous one's timeline point |   6.90 |        34.7 |

Events cost a third more than a barrier and buy little on RADV (above).
Emulated, the blog's memory counters would be events within a queue and
timelines across queues. Vulkan has no command that waits on a value in GPU
memory: `VK_AMD_buffer_marker` writes one but nothing waits on it, and a
shader spinning on memory has no forward-progress guarantee. So the emulation
gives up the blog's arbitrary 64-bit counters and comparison operators, and
measures no better than what the model already has.

### `GENERAL` image layouts

A 4096² rgba8 target, cleared and covered by a full-screen triangle, then
every texel sampled by a compute shader. "Optimal" is the same image
through `COLOR_ATTACHMENT_OPTIMAL` → `SHADER_READ_ONLY_OPTIMAL`, with a
descriptor written for that layout.

| `VK_KHR_unified_image_layouts` | Layouts | Content  | Render ms | Sample ms |
| ------------------------------ | ------- | -------- | --------: | --------: |
| enabled                        | GENERAL | constant |     0.210 |     0.173 |
| enabled                        | GENERAL | noise    |     0.209 |     0.233 |
| enabled                        | optimal | constant |     0.209 |     0.169 |
| enabled                        | optimal | noise    |     0.210 |     0.230 |
| not enabled                    | GENERAL | constant |     0.210 |     0.173 |
| not enabled                    | GENERAL | noise    |     0.209 |     0.233 |
| not enabled                    | optimal | constant |     0.208 |     0.169 |
| not enabled                    | optimal | noise    |     0.208 |     0.230 |

No measurable difference, even without the extension: RDNA 4 compresses in
every layout. Constant content samples about a quarter faster than noise in both, so
`GENERAL` does not turn compression off. This says nothing about GPUs that do
decompress for `GENERAL`: pc2-local's Vega, which lacks the extension, is the
next machine to measure.

## The validation question

**What each check catches:**

| Mistake                                                                    | syncval (address) | syncval (twin) | hardware                | RHI tracker |
| -------------------------------------------------------------------------- | :---------------: | :------------: | ----------------------- | :---------: |
| A missing barrier between two commands (copies, attachments)               |        no         |  yes, mostly   | sometimes               |     yes     |
| A missing barrier with a shader on either side (pointers, descriptor heap) |        no         |       no       | usually, on RADV        |     yes     |
| A barrier to the wrong stage or access                                     |        no         |       no       | never on RADV           |     yes     |
| CPU against in-flight GPU work (data, descriptors, readback)               |        no         |       no       | yes, on both drivers    |     yes     |
| A missing host barrier before readback                                     |        no         |       no       | never (coherent memory) |     yes     |
| Aliasing without the barrier or `initializeTexture`                        |        no         |       no       | never on RDNA 4         |     yes     |
| A missing timeline wait, same queue                                        |        no         |       no       | never on RADV           |     yes     |
| A missing timeline wait, across queues                                     |        no         |       no       | always                  |     yes     |

**The twin catches mistakes between two commands, and only those.** In this
API the producer or the consumer is nearly always a shader, and syncval
cannot know what a shader reads through a pointer. That is by design, not a
gap the twin could close. **Hardware tests catch real races, on one GPU's
timing:** the weakened barriers, the missing host barrier and the aliasing
mistakes are all wrong by the spec, and never failed. **Only a tracker that
knows each shader's accesses catches every class.**

**What an RHI debug mode needs**, from the prototype:

1. **Command accesses**, which the backend already has: copy ranges, index
   and indirect ranges, attachments with their load and store ops, the
   texture behind each copy. About 100 lines in the backend.
2. **Shader accesses.** For each draw and dispatch: which ranges it reads and
   writes, at which stage. In the prototype the harness declares them. In a
   sparkles RHI, typed roots provide them. A root field
   `GpuPtr!(T, Access.write)` with its element count beside it, read by
   introspection at record time, gives the range. Descriptor slots resolve
   to textures at submission. Draws that index memory arbitrarily declare the
   whole allocation. About 200 lines, plus the typed-pointer work already in
   the plan.
3. **The hazard model**: replay at submission in queue order, logical stage
   expansion, chained execution scopes, availability for WAW, RAW and WAW
   against visibility, WAR against execution, timeline waits as full
   dependencies, and resolving submissions the CPU has waited for. The
   prototype's 336 lines with linear scans; an interval map would make it
   fast enough to leave on in debug builds.
4. **The CPU**: CPU writes and reads checked against the timeline points the
   CPU has observed, and readback against host barriers. The prototype
   asks the program to declare CPU writes. A debug mode could catch the
   undeclared ones by `mprotect`ing mapped ranges while they are in flight
   (not tried).
5. **The API's own rules**: aliasing and `initializeTexture`, a root's
   lifetime, pool reset only after completion.

The whole thing is about 1–1.5k lines of D. Syncval is tens of thousands of
lines of C++, because Vulkan's rules are more general than these.

**What it cannot see:** whether a shader stays inside what it declared.
GPU-AV-style bounds checks on typed pointers in debug shaders would close
that (P5's D shaders could emit them), and the corpus on hardware stays as
the end-to-end check.

**Recommendation.** Build an **RHI debug mode** (the tracker, fed by the
backend's commands and the typed roots) rather than a Vulkan layer of our
own. A layer sees only Vulkan calls, so it would have to rediscover the
shader accesses that the RHI's types state. Keep the **twin** as a cheap
extra check for command-to-command hazards. It costs one environment
variable and the ported address map (about 100 lines). Run the **corpus** on lavapipe in CI
and on RADV locally, as the oracle that the tracker's model matches the
hardware's. **File the syncval issue** below, so that the command half
eventually works without the twin. It will never cover the shader half.

## Drafted upstream issue (not filed)

For [KhronosGroup/Vulkan-ValidationLayers](https://github.com/KhronosGroup/Vulkan-ValidationLayers/issues):

> **Synchronization validation does not track VK_KHR_device_address_commands**
>
> **Environment.** Vulkan-ValidationLayers 1.4.363 (nixpkgs), Mesa 26.2.5
> RADV (RX 9070 XT, RDNA 4) and lavapipe, Linux. Device created with
> `VK_KHR_device_address_commands` and `VK_EXT_descriptor_heap`.
>
> **What happens.** A render pass writes a colour attachment (`GENERAL`),
> then the image is copied to memory with no barrier in between.
> With `vkCmdCopyImageToBuffer2` syncval reports `SYNC-HAZARD-READ-AFTER-WRITE`
> at `VK_PIPELINE_STAGE_2_COPY_BIT`. With `vkCmdCopyImageToMemoryKHR` into
> the same `VkBuffer`'s device address it reports nothing. The race is real:
> on RADV the read-back image is stale in every iteration. The same holds for
> `vkCmdCopyMemoryKHR` against `vkCmdCopyBuffer2`. We expect the same for
> `vkCmdBindIndexBuffer3KHR`, `vkCmdDrawIndirect2KHR`,
> `vkCmdDrawIndexedIndirect2KHR` and `vkCmdDispatchIndirect2KHR`, by
> inspection: the same API lowered to their classic forms is reported.
>
> **Expected.** Hazard tracking for the address ranges these commands read
> and write. With `VK_ADDRESS_COMMAND_FULLY_BOUND_BIT_KHR` each range lies
> in one buffer. A device-address → `VkBuffer` lookup, which GPU-AV already
> keeps, would map it to the buffer ranges syncval tracks today. The image
> side of the image↔memory copies is not reported either, so the copy is
> missing from the image's access history too.
>
> **Reproducer.** ~70 lines on top of a small headless backend:
> `tests_syncval_probe.d` in the sparkles repository (mode 0: address command,
> no report; mode 1: classic command, reported). A standalone C reproducer
> can follow if useful.

Check a newer layer before filing. Nixpkgs pins 1.4.363, and the fix may
already be upstream.

## What was surprising

- **Not one of the shader-side hazards is visible to syncval**, twin or not.
  The twin was expected to recover the hazards around index and indirect
  arguments, but their producer is a compute shader writing through a
  pointer, so syncval sees a read with no write before it. It recovers only
  command-to-command hazards.
- **RADV forgives weakened barriers.** A barrier to `compute` before an
  indirect read, or to `fragment` before a vertex read, never failed in 200
  iterations. RADV's barriers wait for idle and flush more than the masks
  ask, so a test that passes on RADV proves only that a barrier exists.
- **lavapipe misses almost everything** except races against the CPU and its
  own deferred rasterization. It executes one command at a time. As a CI
  driver it suits the tracker and the twin, not empirical race tests.
- **`MemoryType.readback` is uncached VRAM on a discrete GPU.** The original
  requires `DEVICE_LOCAL | HOST_VISIBLE | HOST_COHERENT` for every
  CPU-visible type and only prefers `HOST_CACHED` for readback. RADV has no
  cached device-local type, so readback lands in write-combined VRAM, and
  plain CPU reads take about a microsecond per word. Checking 4 MiB took
  about a second until `fetch` used `movntdqa` streaming loads. For the API,
  readback should require `HOST_CACHED` and drop `DEVICE_LOCAL` (system
  memory, written over PCIe). That belongs to P2/P4's memory questions.
- **Workgroups run in order, which hides RAW races.** A consumer that walks
  its data in the producer's order rarely overtakes it (0 of 200). Walking
  backwards fails 178 of 200 times. Race tests must order their accesses
  against the scheduler.

## Open problems

- **Retest on hardware that decompresses**: the aliasing, `noinit` and
  layout rows on pc2-local's Vega (no unified layouts) and on Apple through
  KosmicKrisp (P4a). RDNA 4 and lavapipe forgive them.
- **The tracker trusts the declarations.** Typed roots and debug-shader
  bounds checks (P5) would make them sound. Until then, an undeclared access
  is invisible to it.
- **syncval and render→render**: why two dynamic-rendering passes on one
  attachment with no barrier are not reported (an implicit ordering in the
  layer, or a gap) is unexplained.
- **Events on RADV**: whether `vkCmdSetEvent2` stalls the command processor
  until the producer finishes (which would explain the 0.2 ms) was inferred
  from timing, not read in the driver.
- **A newer validation layer** may already track address commands. Check
  before filing.
