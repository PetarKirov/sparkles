---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Testing and evidence

## Abstract

This page names the oracle for each obligation of the `sparkles:rhi`
specification, the scenarios that falsify it, and the evidence that exists.
The library itself has no implementation; every evidence record below is
about the research prototypes, which implement the model the specification
describes, run on the configurations named below.

## Introduction

An oracle is the source of an expected result, chosen to be independent of
the code under test. Graphics code offers several: a published C++
implementation of the same model, readback of values a test computed on the
CPU, a different renderer drawing the same frame, a deliberately broken
program that must be caught, and a mathematical model of an allocator's free
space. Each oracle below says what it can and cannot see; some are planned,
and say so.

The [evidence ledger](#_4-evidence-ledger) uses the statuses of [Writing
Specification Docs](../../guidelines/spec-docs.md#keep-evidence-scoped-and-honest),
applied to the prototypes:

- **verified**: the oracle's acceptance scenarios passed on a prototype that
  implements the obligation as specified, on the named configurations.
- **partial**: a prototype covers part of the obligation; the ledger names
  the missing part.
- **unverified**: no prototype implements the obligation as specified; the
  evidence column names the finding it comes from.

Conformance of the library itself is unverified for every requirement until
its own suite runs ([the plan](./PLAN.md)).

## 1. Configurations

| Name     | Hardware and driver                                                                 |
| -------- | ----------------------------------------------------------------------------------- |
| RADV     | AMD RX 9070 XT (RDNA 4), Mesa 26.2.5 RADV, Linux                                    |
| lavapipe | Mesa 26.2.5 lavapipe on the same host                                               |
| Metal    | Apple M4 Max, macOS 27.2, Metal 4                                                   |
| KK, MVK  | The same Mac through KosmicKrisp (Mesa 26.2.5) and MoltenVK 1.4.2                   |
| Layers   | Khronos validation 1.4.363 with synchronization and GPU-assisted validation enabled |

The prototypes select Mesa 26.2.5 explicitly through `VK_DRIVER_FILES`,
because the hosts' system Mesa lacks the extensions.

## 2. Runs

Each run is a command in a prototype's directory under [the
experiments](../../research/rhi/experiments/README.md), in the repository's
development shell. Every result file sits in that prototype's `results/`
directory, produced by the code committed beside it; all were recorded
between 2026-12-12 and 2026-12-17.

| Run | Prototype                     | Command                                                                                                                                                    | Configurations         | Result                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| --- | ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| T1  | `p1-nga-port`                 | `./run.sh radv test`, `./run.sh lvp test`, each also with `--validate`                                                                                     | RADV, lavapipe, Layers | 16 tests pass, among them `nga.shaderAbi.concurrentDisjointSlots`, `nga.deviceSelection.namesWhatIsMissing` and `nga.textureHeap.placementOffsetsChecked` ([`validation-radv-d-tests.txt`](../../research/rhi/experiments/p1-nga-port/results/validation-radv-d-tests.txt), [`validation-lvp-d-tests.txt`](../../research/rhi/experiments/p1-nga-port/results/validation-lvp-d-tests.txt)); the layers report only settings notices                                                                        |
| T2  | `p4-metal`                    | `./run.sh test --validate`                                                                                                                                 | Metal                  | 9 of 10 pass; the render-pass timestamp entry is left unwritten by the driver                                                                                                                                                                                                                                                                                                                                                                                                                              |
| T3  | `p4a-kosmickrisp`             | `./run.sh kk test`, `./run.sh mvk test`                                                                                                                    | KK, MVK                | KK: 9 passed, 1 failed (render continuation, timestamps), 1 skipped (the D-shader test). MVK: 9 passed, 1 failed, 1 skipped as reported; 10 passed, 1 skipped only with `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`, past the driver's descriptor-set limit ([`test-kk.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-kk.txt), [`test-mvk.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-mvk.txt))                                                                       |
| T4  | `p2-painter`                  | `./oracle.sh`, `./paint.sh`, with `P2_ICD=radeon P2_OUT=out-radv` for RADV                                                                                 | RADV, lavapipe         | 178 frames per driver exact but text-lab's 4 (the loupe, not drawn) and, on lavapipe, one pixel of the synthetic sRGB frame off by 1/255 ([`painter-radv.txt`](../../research/rhi/experiments/p2-painter/results/painter-radv.txt), [`painter-lvp.txt`](../../research/rhi/experiments/p2-painter/results/painter-lvp.txt))                                                                                                                                                                                |
| T5  | `p4-metal`, `p4a-kosmickrisp` | `./paint.sh paint`; `./run.sh kk paint`                                                                                                                    | Metal against MVK, KK  | Metal: 166 of 178 exact, 8 within 1/255 in at most 5 pixels; KK: all but the loupe                                                                                                                                                                                                                                                                                                                                                                                                                         |
| T6  | `p3-sync`                     | `./run.sh radv corpus-stress 200`, `./run.sh lvp corpus-stress 50`, `corpus-syncval` in both modes                                                         | RADV, lavapipe, Layers | Every correct variant correct; tracker 25 of 25, syncval 0 or 2 of 25                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| T7  | `p6-present`                  | `./run.sh x11 lvp`, `./run.sh wayland lvp`, `./run.sh wayland radv`                                                                                        | lavapipe, RADV         | 2,932 frames read back exact; last frames equal the compositor's                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| T8  | `p6-present`                  | `./run.sh loss lvp`, `./run.sh loss radv`, `./run.sh x11-present-loss`, `./run.sh cancel lvp`, `./run.sh cancel radv`                                      | lavapipe, RADV         | 35 loss checks pass, 9 on the retire queue with fake timelines; present and acquire report a loss injected between them; rebuild 17–19 ms; with submissions of about 1 ms, two in flight, a join after a cancel took a median of 2.08 ms, at most 2.15 ms, in 30 trials on RADV, and 2.27 ms, at most 3.16 ms, on lavapipe ([`cancel-radv.txt`](../../research/rhi/experiments/p6-present/results/cancel-radv.txt), [`cancel-lvp.txt`](../../research/rhi/experiments/p6-present/results/cancel-lvp.txt))  |
| T9  | `p7-range-alloc`              | `./run.sh test`, `./run.sh bench 7` (pinned; the load average is recorded), `./run.sh traces`                                                              | host CPU               | 99 tests pass ([`tests.txt`](../../research/rhi/experiments/p7-range-alloc/results/tests.txt)); `OffsetHeap` and `TlsfHeap` place as the C++ allocator does on 1.27 M allocations, and net of each language's empty replay loop `TlsfHeap` runs 6.2–10.8 % fewer instructions per operation, in less time, on all four traces ([`bench-d.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt), [`bench-cpp.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-cpp.txt)) |
| T10 | `p7-range-alloc`              | From `p2-painter`: `./build/p2-painter out/NAME.p2l --reference out/NAME --name NAME --repeat 10` per recording, and the same against `out-radv` with RADV | lavapipe, RADV         | Every pass identical to the first; heap and slots constant from pass 1 to 10 ([`p2-repeat-lvp.txt`](../../research/rhi/experiments/p7-range-alloc/results/p2-repeat-lvp.txt), [`p2-repeat-radv.txt`](../../research/rhi/experiments/p7-range-alloc/results/p2-repeat-radv.txt))                                                                                                                                                                                                                            |
| T11 | `p5-d-shaders`                | `./build.sh`, then P1's `root_data` test and benchmark                                                                                                     | RADV, lavapipe         | Readback checks pass. Median GPU times: on RADV within 0.6 µs of Slang's at every N, while rounds of both languages sit at two clock levels up to 26 % apart; on lavapipe 3.2–3.4 % below Slang's, inside round-to-round ranges of up to 18 % ([P5's results](../../research/rhi/experiments/p5-d-shaders/README.md#results))                                                                                                                                                                              |
| T12 | `p4a-kosmickrisp`             | From `p1-nga-port`: `dub test -c unittest-di`, under the layers; from `p2-painter`: `./build/p2-painter-di` per recording                                  | RADV, lavapipe, Layers | With non-uniform indices: 15 pass, 1 skipped (D shaders), notices only ([`test-di-radv.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-di-radv.txt), [`test-di-lvp.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-di-lvp.txt)); P2's frames as on the heap path ([`paint-di-radv.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/paint-di-radv.txt), [`paint-di-lvp.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/paint-di-lvp.txt))      |

## 3. Oracles

1. **The C++ original.** `sebbbi/NoGraphicsAPI` at `ffd9f2ab`, built
   headless, passes its own tests on RADV and lavapipe. Its tests, ported,
   are the functional suite, and its precompiled shaders run unchanged under
   the port. It shares the model, so it cannot reveal a flaw of the model; it
   reveals a port that differs from it. Covers RHM, RHD, RHP2–RHP3, RHC,
   RHQ1–RHQ4.
2. **Readback against CPU values.** Every functional test reads results back
   and compares them with values the test computed. Covers the same.
3. **The reference canvas.** Frames recorded from Sparkles applications are
   replayed through the [reference canvas](../../glossary.md#reference-canvas)
   and through a painter on the model, on the same GPU, and compared pixel
   by pixel. The canvas is an independent renderer with its own binding
   model. Covers RHB15, RHM10.
4. **The hazard corpus.** The [hazard corpus](../../glossary.md#hazard-corpus)
   holds eighteen producer–consumer scenarios, each with a correct variant,
   and 25 broken variants in total. Values change every iteration and are
   read in the order most likely to race. Correct variants must always pass;
   broken variants measure the checkers: the validation layer, the hardware
   and the debug mode. Covers RHS, RHV3, RHV5.
5. **Interval-set models.** Seeded random operation sequences on each range
   allocator are checked after every step against a set of intervals, for
   overlap, bounds, alignment, `owns`, `available`, completeness and
   retirement order. Nine planted bugs, one at a time, were each caught at
   seed 0, within 1,200 steps. Covers RAL.
6. **Placement equivalence.** The offset heap and the tagless heap are
   checked against the C++ utility's allocator on recorded traces, the
   tagless heap against the offset heap under aligned requests too, and the
   bitmap allocator against Phobos's `BitmappedBlock` over mapped address
   space, for identical placements. The same trace replays count each
   allocator's time and instructions against the C++ allocator's. Covers
   RAL8–RAL9, RAL15–RAL16.
7. **The compositor's screen.** Each presentation run's last frame, read back
   from the swapchain image, is compared with a screenshot the compositor
   took. Covers RHW.
8. **Injected loss.** A device marked lost on demand exercises every call
   that must report it. Covers RHQ5–RHQ9 and RHQ12; for RHQ8, destroying
   between the loss and the drain is not yet part of it. It cannot show what
   a real GPU hang does, nor that a driver's drain is complete.
9. **The programmer-error corpus** (planned). One program per error RHV4
   lists, each with a correct twin differing only in that error. The debug
   mode must flag the error once and the twin never. Covers RHV4, RHC4,
   RHM4 and RHS2.
10. **Fault injection** (planned). A backend hook makes the next native
    object creation fail: a view or sampler for a descriptor write, a heap
    past the live-heap limit, a depth-stencil state while recording. The
    caller must see the failure value and unchanged state. Covers RHG1,
    RHD3, RHM5 and RHP7.
11. **Binary mismatch** (planned). PSO creation from a binary of each other
    path, from a truncated binary, and with a stated workgroup size that
    differs from the module's: each must fail with a value, never crash.
    Covers RHP1 and RHP4.
12. **Callback and concurrency probes** (planned). A diagnostic callback that
    records its thread and attempts to re-enter the library under a debug
    check (RHG2). Recording from one pool per thread while other threads
    create and destroy objects, under ThreadSanitizer and the validation
    layer's thread checks (RHG3).
13. **Pipeline state scenes** (planned). A strip and a list drawing the same
    quads to identical pixels; a blend-constant erase against a two-PSO
    reference; depth and stencil states switched per draw against the same
    states as separate PSOs. Covers RHP5–RHP7.
14. **Retire-queue scripts.** Timelines advanced by hand through fake
    queries: releases run at, and only at, their points, in the order
    RHQ10 states, and a join runs exactly the releases due. A query that
    fails, with `deviceLost` or another error, on one timeline must leave
    no release that already ran on another in the queue. The same scripts
    on a real device, and on an injected-lost one, check RHQ12. Covers
    RHQ10–RHQ13. Planned, but for the fake-timeline scripts, which T8 runs.
15. **Debug-mode overhead** (planned). P1's per-draw benchmark with the debug
    mode compiled in but not selected, against a build without it. Covers
    RHV1.

16. **Capability and selection audit.** The capability record of each
    device is compared field by field with what the native API reports
    independently (`vulkaninfo`, Metal's feature-set queries), and every
    field a backend cannot measure must be absent (RHG5). Device creation on
    a driver that lacks each required extension in turn — the hosts' system
    Mesa lacks three, and a test hook can hide the others — must fail with
    `unsupported` and name the missing one (RHG6). Planned, but for the
    selection half and the Vulkan paths' failures with capabilities hidden
    by `hideCapabilities`, which T1 and T12 run.
17. **Module interface audit.** `spirv-dis` and `spirv-val` of every module
    built for each Vulkan path, and the Metal library's reflection, are
    checked against that path's interface: the root's storage class,
    binding and offset, the descriptor arrays, and the capabilities allowed
    (RHP2, RHP9, RHP10). The same audit compares a D module with the Slang
    module it replaces (RHP8), as P5 did by hand for buffers.
18. **Per-path conformance.** Oracles 1 to 4 run on every path a backend
    offers: the functional tests, readback, the reference canvas and the
    corpus. A path that passes them meets its mapping requirements
    (RHB1–RHB13) as far as behaviour shows; the platform requirements and
    the build-time selection (RHB1, RHB10, RHB14) are checked by building
    each configuration and creating a device on a platform that lacks the
    required version. Every path ran oracles 1–3; the corpus ran only on
    the Vulkan heap path, and the other paths' runs are planned.
19. **Declaration faults** (planned). Each corpus scenario rerun with one
    pipeline access declaration removed or narrowed: the debug mode must say
    the pipeline is undeclared, or miss exactly the hazard the declaration
    hid, and nothing else (RHV2).
20. **Validation runs.** The functional tests and the painter replay under
    each path's validation of RHV6, as T1 to T3 and T5 ran them, with a
    deliberate error per tool (a wrong present layout, a missing barrier
    between two copies) to show the tool is live (RHV6).
21. **Twin agreement.** The functional tests in twin mode must give the same
    results as in address mode, and synchronization validation must report
    the two command-to-command corpus hazards in twin mode only (RHV7), as
    T6 ran.
22. **Present-mode refusal** (planned). A presenter asked for a present mode
    the surface does not list, read from the surface's own query, must fail
    with `unsupported` and leave no swapchain (RHW8).

## 4. Evidence ledger

The runs are the T-numbers of [section 2](#_2-runs).

| Requirement     | Status     | Runs        | Evidence                                                                                                                                                                                                                                                                                                                                                                                                                        |
| --------------- | ---------- | ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| RHG1            | partial    | T1–T3       | Every backend function is `nothrow @nogc` and returns `GpuError`, but `assertSpirv` and the Metal archive check assert (RHP1), the 65th heap asserts in `BufferAddressMap` (RHM5), and `writeTextureDescriptor` returns nothing (RHD3)                                                                                                                                                                                          |
| RHG2            | partial    | T1          | `setErrorCallback`; synchronous calls with stack buffers; no probe of re-entry or threads (oracle 12)                                                                                                                                                                                                                                                                                                                           |
| RHG3            | partial    | T1          | `nga.renderContinuation.parallelSegmentsTimestampsPoolReuse` records from three threads under the layers' thread checks; no concurrent creation or destruction (oracle 12)                                                                                                                                                                                                                                                      |
| RHG4            | partial    | T1, T8      | The rule is stated in [`api.d`](../../research/rhi/experiments/p1-nga-port/src/nga/api.d); destruction after loss runs in T8; nothing detects a violation without the debug mode                                                                                                                                                                                                                                                |
| RHG5            | unverified | —           | [P4's friction list](../../research/rhi/experiments/p4-metal/README.md#the-friction-list), row 17; the path is a query (`usesHeapEmulation`), not a capability field; oracle 16                                                                                                                                                                                                                                                 |
| RHG6            | partial    | T1, T12     | `createDevice`, `inspectCandidate`, `appendCapabilityDiagnostic`, `hideCapabilities`; `nga.deviceSelection.namesWhatIsMissing` names hidden extensions and features on both Vulkan paths (RADV, lavapipe). Metal names its one requirement, but no run failed creation there; oracle 16                                                                                                                                         |
| RHM1            | partial    | T1–T3, T12  | `createGpuHeap`; every functional test addresses heaps from roots and commands (T1–T3); `nga.gpuHeap.cpuPointerByType` (a CPU pointer for `cpuVisible` and `readback`, none for `gpuOnly`) ran only on Vulkan, RADV and lavapipe, both paths (T1, T12); the failure path returns an empty heap by inspection                                                                                                                    |
| RHM2            | partial    | T6          | The three types exist (`MemoryType`); readback is write-combined video memory on RADV ([P3's surprises](../../research/rhi/experiments/p3-sync/README.md#what-was-surprising))                                                                                                                                                                                                                                                  |
| RHM3            | partial    | T1–T3       | `destroyGpuHeap`, `nga.api.gpuRange.fromHeap`: copies alias by construction; nothing detects a violation without the debug mode (a second destroy)                                                                                                                                                                                                                                                                              |
| RHM4–RHM5       | unverified | —           | P4's friction list, rows 3–4; [P4a's bends](../../research/rhi/experiments/p4a-kosmickrisp/README.md#where-the-api-is-not-honoured), item 5; oracles 9 and 10                                                                                                                                                                                                                                                                   |
| RHM6            | verified   | T1–T3       | `createTextureHeap`: a heap of the size asked, with no CPU address in its type; `nga.textureCopy.pitchRoundTrips`                                                                                                                                                                                                                                                                                                               |
| RHM7            | partial    | T1, T12     | `getTextureSizeAlign`, `createTexture`; Vulkan, both paths, RADV and lavapipe: `nga.textureHeap.placementOffsetsChecked` (aligned offsets succeed; misaligned, past-the-end and wrapping offsets return null; `textureHeapAlignment` a multiple). The Metal backend passes the offset to `newTextureWithDescriptor` unchecked                                                                                                   |
| RHM8            | partial    | T1–T3       | `initializeTexture`, recorded before first use in every test and painter; nothing detects a violation without the debug mode                                                                                                                                                                                                                                                                                                    |
| RHM9            | partial    | T6          | The aliasing scenarios of [`scenarios.d`](../../research/rhi/experiments/p3-sync/src/scenarios.d) pass on RADV and lavapipe; their broken variants never corrupted RDNA 4, so hardware cannot confirm the rule                                                                                                                                                                                                                  |
| RHM10           | verified   | T4, T10     | `TexturePlacement`, `TimelineClock`, `Retiring`; the repeat runs on lavapipe and RADV                                                                                                                                                                                                                                                                                                                                           |
| RHD1–RHD2       | verified   | T1–T3, T12  | `createTextureDescriptorHeap`, `createSamplerDescriptorHeap`, `writeTextureDescriptor`, `copyTextureDescriptors`; `nga.shaderAbi.rootLayoutPointersDescriptorSlots` on RADV, lavapipe (both paths, T12), Metal and KK, and on MVK only with `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`: its 4,000-slot sampler heap is past MVK's reported 1,212-descriptor set                                                                    |
| RHD3            | unverified | —           | P4a's bends, item 3: a failed write reaches only the callback; oracle 10                                                                                                                                                                                                                                                                                                                                                        |
| RHD4            | partial    | T6          | The corpus scenario of a slot rewritten by the CPU; `Tracker` reports its broken variant; RADV and lavapipe only                                                                                                                                                                                                                                                                                                                |
| RHD5            | partial    | T1, T12     | `nga.shaderAbi.concurrentDisjointSlots`: four threads write and copy their own slots 2,000 times each, checked in the shader, under the layers, on the heap path and on the emulated path with its lock (RHB9), on RADV and lavapipe; Metal and the Mac's emulated drivers never ran it                                                                                                                                         |
| RHD6            | partial    | T1–T3       | `setTextureDescriptorHeap`, `setSamplerDescriptorHeap`: later draws and dispatches index the heap set (the shader ABI test, P2's painter); switching to another heap within one command buffer never ran                                                                                                                                                                                                                        |
| RHD7            | unverified | T3          | `probe.gpuav.pastTheSet`, `probe.gpuav.unwrittenSlots`: the layer misses an index past one heap; no debug mode                                                                                                                                                                                                                                                                                                                  |
| RHP1            | unverified | —           | `assertSpirv` asserts rather than failing, and the path is chosen by build configuration, not reported; oracle 11                                                                                                                                                                                                                                                                                                               |
| RHP2–RHP3       | verified   | T1, T11     | `createRasterPso`, `createComputePso`; `nga.shaderAbi.rootLayoutPointersDescriptorSlots`; [P5's target ABI](../../research/rhi/experiments/p5-d-shaders/README.md#the-target-abi)                                                                                                                                                                                                                                               |
| RHP4–RHP6       | unverified | —           | P4's friction list, row 2; [P2's findings](../../research/rhi/experiments/p2-painter/README.md#findings-for-the-rhi), items 3–4; oracles 11 and 13                                                                                                                                                                                                                                                                              |
| RHP7            | partial    | T2          | `setDepthStencil`; the Metal backend caches states per pool; skipping a draw on failure is not implemented                                                                                                                                                                                                                                                                                                                      |
| RHP8            | partial    | T11         | `nga.rootData.dShader`: D shaders bind as Slang's for buffers on the heap path; no D textures, and no emulated-path or Metal D modules; oracle 17                                                                                                                                                                                                                                                                               |
| RHP9            | partial    | T3, T5, T12 | The emulated-path headers and SPIR-V of [P4a's shader ABI](../../research/rhi/experiments/p4a-kosmickrisp/README.md#the-shader-abi); oracle 17. With every index non-uniform, the tests and P2's frames pass on RADV and lavapipe (T12); KK and MVK ran the shaders before that marking and must run them again                                                                                                                 |
| RHP10           | verified   | T2, T5      | [The Metal backend](../../research/rhi/experiments/p1-nga-port/src/nga/metal/backend.d); P1's tests and P2's frames on Metal; oracle 17                                                                                                                                                                                                                                                                                         |
| RHC1–RHC2       | partial    | T1–T3       | `createCommandPool`, `resetCommandPool`; the tests record one thread per pool, submit once, keep roots until the point and reset after it; nothing detects a violation without the debug mode                                                                                                                                                                                                                                   |
| RHC3            | verified   | T1–T3       | `beginRenderPass` asserts one to eight colour attachments and sets the viewport, scissor and depth-stencil defaults, which the render-continuation and painter draws rely on; a `set` call outside a pass is overwritten by the next `beginRenderPass`                                                                                                                                                                          |
| RHC4            | partial    | T2          | The Metal backend requires the rebind; the Vulkan backend accepts a dispatch without it; no PSO-less check (oracle 9)                                                                                                                                                                                                                                                                                                           |
| RHC5            | partial    | T1–T3       | `nga.renderContinuation.parallelSegmentsTimestampsPoolReuse` submits its segments together, in order; nothing detects a violation without the debug mode                                                                                                                                                                                                                                                                        |
| RHC6            | partial    | T1–T3       | `drawIndexed`, `drawIndirect`, `drawIndexedIndirect`, `dispatchIndirect` take GPU ranges: `nga.commandAddresses.indexedIndirectOffsetsAndStrides`; a range across heaps (RHM4) or off its argument's alignment is not checked                                                                                                                                                                                                   |
| RHC7            | partial    | T1          | `copyMemory`, `copyMemoryToTexture`, `copyTextureToMemory`; no texture-to-texture copy or blit (P2's findings, item 5)                                                                                                                                                                                                                                                                                                          |
| RHC8–RHC9       | partial    | T2, T3      | `writeTimestamp`, `readTimestamps`; `probe.timestamps.insideRenderPass` reproduces KK's zeros; unwritten entries read back as times, and no precision class is reported                                                                                                                                                                                                                                                         |
| RHS1, RHS3–RHS6 | partial    | T6          | `barrier`; every correct variant of [`scenarios.d`](../../research/rhi/experiments/p3-sync/src/scenarios.d) correct on RADV (200 iterations) and lavapipe (50); the corpus never ran on Metal or KK                                                                                                                                                                                                                             |
| RHS2            | partial    | T2          | The Metal backend asserts outside render passes; the Vulkan backend accepts a barrier inside one                                                                                                                                                                                                                                                                                                                                |
| RHS7            | partial    | T6          | As RHS1: RADV and lavapipe only; Metal and KK are the gap                                                                                                                                                                                                                                                                                                                                                                       |
| RHQ1–RHQ2, RHQ4 | verified   | T6, T8      | `submit`, `waitTimeline`, `queryTimeline`, `createTimelineSemaphore`, as every T1 test uses them; P3's cross-queue scenarios wait on timelines, with the compute queue after the general ones on RADV; `p6 loss`: a query returns the value reached, a bounded wait `timeout`; copy-only queues never ran                                                                                                                       |
| RHQ3            | partial    | T1, T8      | The prototypes signal increasing values; nothing in them checks a program that does not, and no run submitted a value already signalled                                                                                                                                                                                                                                                                                         |
| RHQ5            | partial    | T8          | Loss as a value: `submit`, `waitTimeline`, `queryTimeline`, `waitIdle` in `p6 loss`, `Presenter`'s present and acquire after `injectDeviceLossNow` (lavapipe, X11). Every call is `nothrow` and present is `@nogc`, but `acquire` is not: its swapchain rebuild allocates on the GC (checked at compile time in `p6 loss`'s source)                                                                                             |
| RHQ6            | partial    | T8          | `waitIdle` drains under injected loss, and a failed wait (`injectWaitIdleFailures`) reports its own error, not `deviceLost`; never observed after a real hang                                                                                                                                                                                                                                                                   |
| RHQ7            | verified   | T8          | `deviceGeneration`; [P6's loss results](../../research/rhi/experiments/p6-present/README.md#device-loss)                                                                                                                                                                                                                                                                                                                        |
| RHQ8            | partial    | T8          | Destruction after the drain runs in T8. `destroyGpuHeap`, `destroyTexture` and the other destroy calls release native objects at once on a lost device too; destroying between an injected loss and `waitIdle`, deferred to the drain, is neither implemented nor tested                                                                                                                                                        |
| RHQ9            | partial    | T8          | `injectDeviceLoss`, `injectDeviceLossNow`; every call reports the injected loss, but no real loss was observed to compare its effects with (RHQ6)                                                                                                                                                                                                                                                                               |
| RHQ10           | partial    | T8          | `RetireQueue`, `retireQueueChecks`: run-once, point order on one timeline (also interleaved with another, while it moves), the order retired across two, and a failed query on a second timeline, all on fake timelines; never on two real semaphores; oracle 14                                                                                                                                                                |
| RHQ11, RHQ13    | verified   | T8          | `RetireQueue`; [P6's join latencies](../../research/rhi/experiments/p6-present/README.md#join-on-cancel)                                                                                                                                                                                                                                                                                                                        |
| RHQ12           | partial    | T8          | `RetireQueue`'s join returns `deviceLost` and holds releases; the caller's `waitIdle`, then `releaseAfterDrain`, runs them; injected loss only                                                                                                                                                                                                                                                                                  |
| RHW1            | partial    | T7          | `Presenter`: one window per run on X11 and Wayland; several windows, a lost surface, and AppKit, Android and Win32 surfaces never ran                                                                                                                                                                                                                                                                                           |
| RHW2–RHW7       | partial    | T7, T8      | `Presenter`, `AcquireResult`, `waitPresented`, `submitExtended`; Vulkan only, on Xvfb, Weston and headless Weston; no Metal presenter (Q8)                                                                                                                                                                                                                                                                                      |
| RHW8            | partial    | T7          | `PresenterDesc` takes the mode at creation; a mode the surface lacks falls back instead of failing; oracle 22                                                                                                                                                                                                                                                                                                                   |
| RHB1–RHB2       | verified   | T1          | [The Vulkan backend](../../research/rhi/experiments/p1-nga-port/src/nga/vulkan/backend.d); oracle 18                                                                                                                                                                                                                                                                                                                            |
| RHB3–RHB9       | partial    | T3, T5, T12 | `usesHeapEmulation`, `heapEmulationCounts`; the emulated path also passes on RADV and lavapipe (T12); the path is chosen by build configuration and environment, not by device creation; oracle 18                                                                                                                                                                                                                              |
| RHB10–RHB13     | verified   | T2, T5      | The Metal backend; P1's tests on Metal, except the timestamp entry the driver leaves unwritten; oracle 18                                                                                                                                                                                                                                                                                                                       |
| RHB14           | partial    | T2, T3      | The Metal and `-di` configurations of [P1's recipe](../../research/rhi/experiments/p1-nga-port/dub.sdl); Metal is the default without a presenter; oracle 18                                                                                                                                                                                                                                                                    |
| RHB15           | partial    | T4, T5      | Within tolerance on RADV, lavapipe, Metal and KK but for text-lab's loupe (no blit); the corpus part is RHS7's gap                                                                                                                                                                                                                                                                                                              |
| RHV1, RHV4      | unverified | —           | [P3's recommendation](../../research/rhi/experiments/p3-sync/README.md#the-validation-question); oracles 9 and 15                                                                                                                                                                                                                                                                                                               |
| RHV2–RHV3       | partial    | T6          | `Tracker` in [`tracker.d`](../../research/rhi/experiments/p3-sync/src/tracker.d); accesses declared by the harness, not by pipelines; oracle 19                                                                                                                                                                                                                                                                                 |
| RHV5            | partial    | T6          | `Tracker`: 25 of 25 broken variants, none of the correct ones; no programmer-error corpus                                                                                                                                                                                                                                                                                                                                       |
| RHV6            | partial    | T1–T5       | Clean on RADV, lavapipe and KK under the layers, and on Metal under API and shader validation ([`validation-d-tests.txt`](../../research/rhi/experiments/p4-metal/results/validation-d-tests.txt), [`validation-painter.txt`](../../research/rhi/experiments/p4-metal/results/validation-painter.txt)); GPU-assisted validation does not compile on MVK; oracle 20                                                              |
| RHV7            | verified   | T6          | `usesClassicCommands`; P3's twin runs; oracle 21                                                                                                                                                                                                                                                                                                                                                                                |
| RAL1–RAL2       | verified   | T9          | `Extent`, `isRangeAllocator`; `extent.basics`, `extent.concept`, `combinators.segregator.unitMismatchRejected`, `compose.everyPairTwoDeep`, `allocatorList.whatDropsAPendingSpace`                                                                                                                                                                                                                                              |
| RAL3            | verified   | T9          | `hasPrimitive`, `hasPrimitiveIn`; `extent.capabilityTraits.signatureMismatch`, `extent.capabilityTraits.exactTypes`, `extent.capabilityTraits.introspected`, `extent.capabilityTraits.templatesAndReceivers`, `matrix.malformedPrimitivesThroughEveryCombinator`, `extent.capabilityTraits.privateOverloadsDoNotCount`, `matrix.retiring.voidClockOverBindings`, `compose.everyPairTwoDeep`                                     |
| RAL4–RAL5       | verified   | T9          | `HostArray`, `MaskedArray`; `safety.tupleofYieldsNothingToReadThrough`, `safety.reviewSequencesDoNotCompile`, `safety.trustedMembersRestOnSystemFields`, `safety.booksStayWithTheirHost`, `safety.constructorCalledAgain`, `safety.onlyPlainValues`, `safety.hooksThatThrow`, `bound.failedPlacementKeepsEarlierUndo`, `compose.everyPairTwoDeep`                                                                               |
| RAL6            | verified   | T9          | `tryRoundUp`, `granulesOf`; the model tests; `extent.checkedArithmetic`, `bump.expandNearUlongMax`, `bitmap.hugeRequestsNeverWrap`, `offsetHeap.hugeRequestsAndWideAlignments`, `tlsfHeap.hugeRequestsNeverWrap`, `tlsfHeap.alignedPaddingPast32Bits`, `combinators.segregator.expandNearUlongMax`                                                                                                                              |
| RAL7–RAL9       | verified   | T9          | `BumpRange`, `BitmapBlocks`, `OffsetHeap`; `model.bumpRange`, `bump.alignedPaddingPinsEarlierExtents`, `model.bitmapBlocks.heap`, `model.offsetHeap.bytes`, `offsetHeap.alignedAllocateIsComplete`, `offsetHeap.capFailsAlignedRequests`; `equivalence.bitmapBlocksVsPhobosBitmappedBlock`; [placements](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt)                                                     |
| RAL10           | verified   | T9          | `Retiring`; `model.retiring`, `retiring.parentRefusesOutOfOrderFree`, `retiring.refusedWhenAlreadyDue`, `retiring.overBoundReleasesOnce`, `retiring.failedRequestStillCollects`, `retiring.voidClockOverBound`, `retiring.allocateAllAndExpandCollectFirst`, `equivalence.retiringAtReachedPointsIsTheParent`                                                                                                                   |
| RAL11           | verified   | T9          | `Bound`; `bound.texturesByRequirements`, `bound.exhaustedParentPlacesNothing`, `bound.failedPlacementAcquiresNothing`, `bound.failedPlacementKeepsEarlierUndo`, `bound.failedPlacementOverFrameRing`, `retiring.overBoundReleasesOnce`, `allocatorList.objectsGoBeforeTheirHeap`, `compose.everyPairTwoDeep`                                                                                                                    |
| RAL12–RAL14     | verified   | T9          | `AllocatorList`, `FrameRing`, `Segregator`, `StatsCollector`; `model.allocatorList`, `allocatorList.strideAndAlignment`, `allocatorList.spacesStayInTheirStride`, `allocatorList.objectsGoBeforeTheirHeap`, `allocatorList.whatDropsAPendingSpace`, `frameRing.threeFramesInFlight`, `combinators.statsCollector.counts`                                                                                                        |
| RAL15           | verified   | T9          | `TlsfHeap`, `MaskedView`; `model.tlsfHeap.bytes`, `model.tlsfHeap.paged`, `tlsfHeap.alignedAllocateIsComplete`, `tlsfHeap.maxAllocationsAndBookkeeping` (both formulas, a power-of-two cap), `tlsfHeap.paged.leafExhaustion`, `tlsfHeap.paged.foreignExtentInAnUnmadeLeaf`, `equivalence.tlsfHeapPlacesAsOffsetHeap`; [placements](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt)                           |
| RAL16           | verified   | T9          | [`bench-d.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt) against [`bench-cpp.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-cpp.txt), checked by `checkRal16`: net 100.5–136.4 against 107.1–152.9 instructions (6.2–10.8 % fewer), 6.2–18.3 against 8.1–19.9 ns, the same failures and placements; the empty loops: 5.6–5.7 (C++), 6.6–6.8 (D) instructions; one machine, one run |

## 5. Limits of the evidence

- **Prototypes are not the library.** Every `verified` row says that the
  model can meet the obligation; the library must meet it again under its
  own tests.
- **One discrete GPU.** All hardware results come from one RDNA 4 card,
  which forgives weakened barriers and keeps compression metadata coherent.
  The aliasing and layout rules need a GPU that does neither.
- **No real GPU hang.** Device loss was injected. What a hang does to memory
  and to the window system is untested.
- **The validation layer is blind** to address commands and to shader access
  through pointers, so clean runs prove little about synchronization; only
  the corpus and the tracker do.
- **Performance figures are measurements, not bounds.** They are recorded in
  the prototypes' results with their workloads and hardware. RHV1 and RAL16
  are the performance requirements. RHV1's oracle is planned; RAL16's is
  the trace benchmark, which checks the bound itself (`checkRal16`), on one
  machine. Its net time margins (8–24 %, at a load average of 1–3) could move
  with the load; its net instruction margins (6.2–10.8 %) do not, but the
  5 % bound holds by 1.2 points on slots, and by 0.6 with the C++ empty
  loop as compiled before (6.1 instructions per operation, not 5.7).
