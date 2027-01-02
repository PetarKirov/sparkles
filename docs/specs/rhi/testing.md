---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
---

# `sparkles:rhi` — Testing and evidence

## Abstract

This page names the oracle for each obligation of the `sparkles:rhi`
specification, the scenarios that falsify it, and the evidence that exists.
An evidence record below is about the library only where it names the slice of
[the plan](./PLAN.md) that made it, and otherwise about the research prototypes,
which implement the model the specification describes. Each ran on the
configurations named below.
The library's own progress is in [the plan](./PLAN.md).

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

No record of a prototype says anything of the library's own conformance: a
requirement with no record of a slice is unverified there.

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

### Where each check can run

Slices R2 to R5 are accepted on RADV and lavapipe at the pinned Mesa 26.2.5.
Some of their checks need a queue family, an extension or a driver result
those do not have, and the table says where each then runs
([RHI-D111](./decisions.md#rhi-d111-each-acceptance-line-says-where-it-runs)).
A check it does not name runs natively on both. A _native_ run is one of
correct programs: a program that is wrong on purpose is captured before the
native call on every driver, which the table does not repeat. A _model_ run
evaluates the library's own rules, and the native call it would make is
captured and never sent; a _mock_ stands in for the native object; a _hidden_
capability is one
the test hook removes from what the driver enumerates and from what the
library enables, so that the library can neither see nor use it.

| Check                                               | Slice  | Native                                                                        | Model or mock                                                            | Hidden capability                                                                                   |
| --------------------------------------------------- | ------ | ----------------------------------------------------------------------------- | ------------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------- |
| Two queues: S1–S5, L1–L3, oracle 27                 | R2–R4  | RADV: one general and four compute-only queues                                | lavapipe, which has one general queue                                    | none                                                                                                |
| Compute-only queues: oracles 9 and 25               | R2, R3 | RADV                                                                          | lavapipe                                                                 | none                                                                                                |
| Copy-only queues: oracles 9 and 25, RHC10           | R2, R3 | unavailable: no owned device has such a family                                | both: a made-up family, the native calls captured                        | none                                                                                                |
| Timeline distance: oracle 27                        | R3     | the reported limit, compared with the driver's, which is `UINT64_MAX` on both | the boundary, with `maxTimelineStep` lowered to 2^31 − 1 for the test    | none                                                                                                |
| Device refused for a missing requirement: oracle 16 | R2     | the system Mesa 25.2.6, which lacks the three extensions of RHB1              | none                                                                     | each other requirement in turn, on the pinned Mesa                                                  |
| Presenter on the `EXT` maintenance pair: P1         | R5     | the pinned Mesa, which enumerates both pairs                                  | none                                                                     | the `KHR` pair, the test confirming that the `EXT` entry points are the ones called                 |
| Presenter refused with a mixed pair or none: P1     | R5     | the pinned Mesa                                                               | none                                                                     | both pairs, or the `EXT` swapchain extension and the `KHR` surface one, which leaves the mixed pair |
| Presents on a reserved queue: P1                    | R5     | unavailable: on no owned device does queue zero's family have a second queue  | both verdicts in a mock: the library's lock passes, the wrong lock fails | none                                                                                                |
| Presents on the shared queue: P1                    | R5     | RADV and lavapipe, with no verdict                                            | the wrong-lock mock                                                      | none                                                                                                |
| Loss, and each native failure: oracles 8 and 10, F1 | R2, R5 | injected on both                                                              | none                                                                     | none                                                                                                |

R7's checks run on the Metal configuration, which has one queue (RHB20), so
what needs two, oracle 27's two-queue cases and the traces' among them, runs
there through the model, as on lavapipe, its native case unavailable; and the
exits its drivers cannot be
made to take — a `nil`, a layer with no free drawable, an answer that comes
late or for an older size — come from a stand-in for the layer behind the
acquisition thread (oracle 33).

RHV6's clean runs are those of correct programs. A program that is wrong on
purpose runs apart from them, and a validation message it causes is a result
its test expects. It **must not** run on a driver, on any backend: not one
that breaks the native API's valid usage, and not one whose only fault is a
missing or weakened barrier or wait, since Vulkan forbids a program to execute
a data race and its memory model gives one no result
([RHI-D127](./decisions.md#rhi-d127-a-broken-variant-never-runs-on-a-driver)).
Such a program, a broken variant of the hazard corpus and a broken twin of a
trace included, takes the library's real path, the recording, the tracker and
the submission with its replay, as far as the hook of
[RHQ9](./submission.md#_2-device-loss) that captures the native call; where
recording is illegal too, its native recording is captured as well. To show
what a validation layer makes of an illegal recording, a _layer probe_ replays
the captured calls through the layer over a test dispatch table that ends in
the test, so that no call reaches a driver
([RHI-D143](./decisions.md#rhi-d143-what-the-tests-may-hold-and-probe)). Only
the
correct twins run, and their readback and clean layers are what a driver's run
proves. The synchronization validation layer sees a broken variant where it
can report while recording, in one command buffer that is never submitted.

## 2. Runs

Each run is a command in a prototype's directory under [the
experiments](../../research/rhi/experiments/README.md), in the repository's
development shell. Every result file sits in that prototype's `results/`
directory, produced by the code committed beside it; all were recorded between
2026-12-12 and 2026-12-17, but for T13, on 2027-01-02.

| Run | Prototype                     | Command                                                                                                                                                    | Configurations                      | Result                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| --- | ----------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| T1  | `p1-nga-port`                 | `./run.sh radv test`, `./run.sh lvp test`, each also with `--validate`                                                                                     | RADV, lavapipe, Layers              | 16 tests pass, among them `nga.shaderAbi.concurrentDisjointSlots`, `nga.deviceSelection.namesWhatIsMissing` and `nga.textureHeap.placementOffsetsChecked` ([`validation-radv-d-tests.txt`](../../research/rhi/experiments/p1-nga-port/results/validation-radv-d-tests.txt), [`validation-lvp-d-tests.txt`](../../research/rhi/experiments/p1-nga-port/results/validation-lvp-d-tests.txt)); the layers report only settings notices                                                                           |
| T2  | `p4-metal`                    | `./run.sh test --validate`                                                                                                                                 | Metal                               | 9 of 10 pass; the render-pass timestamp entry is left unwritten by the driver                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| T3  | `p4a-kosmickrisp`             | `./run.sh kk test`, `./run.sh mvk test`                                                                                                                    | KK, MVK                             | KK: 9 passed, 1 failed (render continuation, timestamps), 1 skipped (the D-shader test). MVK: 9 passed, 1 failed, 1 skipped as reported; 10 passed, 1 skipped only with `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`, past the driver's descriptor-set limit ([`test-kk.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-kk.txt), [`test-mvk.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-mvk.txt))                                                                          |
| T4  | `p2-painter`                  | `./oracle.sh`, `./paint.sh`, with `P2_ICD=radeon P2_OUT=out-radv` for RADV                                                                                 | RADV, lavapipe                      | 178 frames per driver exact but text-lab's 4 (the loupe, not drawn) and, on lavapipe, one pixel of the synthetic sRGB frame off by 1/255 ([`painter-radv.txt`](../../research/rhi/experiments/p2-painter/results/painter-radv.txt), [`painter-lvp.txt`](../../research/rhi/experiments/p2-painter/results/painter-lvp.txt))                                                                                                                                                                                   |
| T5  | `p4-metal`, `p4a-kosmickrisp` | `./paint.sh paint`; `./run.sh kk paint`                                                                                                                    | Metal against MVK, KK               | Metal: 166 of 178 exact, 8 within 1/255 in at most 5 pixels; KK: all but the loupe                                                                                                                                                                                                                                                                                                                                                                                                                            |
| T6  | `p3-sync`                     | `./run.sh radv corpus-stress 200`, `./run.sh lvp corpus-stress 50`, `corpus-syncval` in both modes                                                         | RADV, lavapipe, Layers              | Every correct variant correct; tracker 25 of 25, syncval 0 or 2 of 25                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| T7  | `p6-present`                  | `./run.sh x11 lvp`, `./run.sh wayland lvp`, `./run.sh wayland radv`                                                                                        | lavapipe, RADV                      | 2,932 frames read back exact; last frames equal the compositor's                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| T8  | `p6-present`                  | `./run.sh loss lvp`, `./run.sh loss radv`, `./run.sh x11-present-loss`, `./run.sh cancel lvp`, `./run.sh cancel radv`                                      | lavapipe, RADV                      | 35 loss checks pass, 9 on the retire queue with fake timelines; present and acquire report a loss injected between them; rebuild 17–19 ms; with submissions of about 1 ms, two in flight, a join after a cancel took a median of 2.08 ms, at most 2.15 ms, in 30 trials on RADV, and 2.27 ms, at most 3.16 ms, on lavapipe ([`cancel-radv.txt`](../../research/rhi/experiments/p6-present/results/cancel-radv.txt), [`cancel-lvp.txt`](../../research/rhi/experiments/p6-present/results/cancel-lvp.txt))     |
| T9  | `p7-range-alloc`              | `./run.sh test`, `./run.sh bench 7` (pinned; the load average is recorded), `./run.sh traces`                                                              | host CPU                            | 99 tests pass ([`tests.txt`](../../research/rhi/experiments/p7-range-alloc/results/tests.txt)); `OffsetHeap` and `TlsfHeap` place as the C++ allocator does on 1.27 M allocations, and net of each language's empty replay loop `TlsfHeap` runs 6.2–10.8 % fewer instructions per operation, in less time, on all four traces ([`bench-d.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt), [`bench-cpp.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-cpp.txt))    |
| T10 | `p7-range-alloc`              | From `p2-painter`: `./build/p2-painter out/NAME.p2l --reference out/NAME --name NAME --repeat 10` per recording, and the same against `out-radv` with RADV | lavapipe, RADV                      | Every pass identical to the first; heap and slots constant from pass 1 to 10 ([`p2-repeat-lvp.txt`](../../research/rhi/experiments/p7-range-alloc/results/p2-repeat-lvp.txt), [`p2-repeat-radv.txt`](../../research/rhi/experiments/p7-range-alloc/results/p2-repeat-radv.txt))                                                                                                                                                                                                                               |
| T11 | `p5-d-shaders`                | `./build.sh`, then P1's `root_data` test and benchmark                                                                                                     | RADV, lavapipe                      | Readback checks pass. Median GPU times: on RADV within 0.6 µs of Slang's at every N, while rounds of both languages sit at two clock levels up to 26 % apart; on lavapipe 3.2–3.4 % below Slang's, inside round-to-round ranges of up to 18 % ([P5's results](../../research/rhi/experiments/p5-d-shaders/README.md#results))                                                                                                                                                                                 |
| T12 | `p4a-kosmickrisp`             | From `p1-nga-port`: `dub test -c unittest-di`, under the layers; from `p2-painter`: `./build/p2-painter-di` per recording                                  | RADV, lavapipe, Layers              | With non-uniform indices: 15 pass, 1 skipped (D shaders), notices only ([`test-di-radv.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-di-radv.txt), [`test-di-lvp.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/test-di-lvp.txt)); P2's frames as on the heap path ([`paint-di-radv.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/paint-di-radv.txt), [`paint-di-lvp.txt`](../../research/rhi/experiments/p4a-kosmickrisp/results/paint-di-lvp.txt))         |
| T13 | `p9-metal-present`            | `./run.sh all`, `./run.sh asleep`                                                                                                                          | Metal (macOS 27.2.1, screen locked) | Every scenario passes, with and without API and shader validation; acquires of 1 to 4 ms kept their timeout to within 15 %, a submitted drawable released unpresented came back while still written, and six injected losses were survived ([`acquire.txt`](../../research/rhi/experiments/p9-metal-present/results/acquire.txt), [`lifetime.txt`](../../research/rhi/experiments/p9-metal-present/results/lifetime.txt), [`losses.txt`](../../research/rhi/experiments/p9-metal-present/results/losses.txt)) |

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
   read in the order most likely to race. Correct variants run and must always
   pass; broken variants never run on a driver, and measure the debug mode, on
   the path that ends at the hook before the native call (RHQ9, RHI-D127).
   What P3 measured by running them, corrupted results on RADV among them
   (T6), is a finding of that prototype and no acceptance run repeats it. Each
   broken variant records the report the debug mode
   owes it (RHV5): an API error for the alias scenario's `noinit`, which keeps
   every barrier and omits only the new texture's initialization, and a hazard
   for each of the other 24 (RHI-D108). Each run records, per driver and
   scenario, whether the correct variant ran, was skipped or cannot run there,
   and that each broken one was captured: lavapipe has no
   compute-only queue, so its cross-queue scenarios are skipped. The correct
   variants and their setup follow the rules as revised: an initialization is
   followed by the barrier any transfer write needs, conflicting submissions
   are ordered by a wait, or on one queue by a barrier (RHS5), and
   an alias scenario creates its textures again in every iteration (RHM8,
   RHM9). P3's scenarios and harness, and P1's texture-upload tests, are
   migrated to those rules before the corpus gates a slice; setup and two
   consecutive alias iterations then run under the debug mode without
   clearing its history, the corrected variants are clean (RHV5), and
   deleting each edge in turn reports the pair it ordered, and deleting the
   initialization reports an API error at the texture's first use. Where a
   scenario loads and stores an attachment, the barrier before it names both the
   read and the write kind (RHS2). Covers RHS,
   RHV3, RHV5.
5. **Interval-set models.** Seeded random operation sequences on each range
   allocator are checked after every step against a set of intervals, for
   overlap, bounds, alignment, `owns`, `available`, completeness and
   retirement order, and, as planned for R1, the point a retiring
   allocator returns with each extent and each `expand`: one, of its one
   timeline, none before the last-use point of any of its units, set by
   a retirement or a bulk reset (RAL10), over a parent nobody else frees
   into. Nine planted bugs, one at a time, were each caught at
   seed 0, within 1,200 steps. Covers RAL.
6. **Placement equivalence.** The offset heap and the tagless heap are
   checked against the C++ utility's allocator on recorded traces, the
   tagless heap against the offset heap under aligned requests too, and the
   bitmap allocator against Phobos's `BitmappedBlock` over mapped address
   space, for identical placements. Where the tagless heap limits granules and
   extents together (RAL15), the check its constructor makes is asked at the
   limit and one below it, by size alone and with no heap built: 2^31 − 2
   granules with one extent are refused, and one granule fewer passes. The
   same trace replays count each
   allocator's time and instructions against the C++ allocator's. Covers
   RAL8–RAL9, RAL15–RAL16.
7. **The compositor's screen.** Each presentation run's last frame, read back
   from the swapchain image, is compared with a screenshot the compositor
   took. Covers RHW.
8. **Injected loss.** A device marked lost on demand exercises every call
   that must report it. Covers RHQ5–RHQ9, RHQ12 and RHQ15: a `waitIdle` made
   to fail repeatedly must return `outOfMemory` for a memory failure and
   `driverError` for an unmapped one, release nothing, and one that never
   succeeds must leave the device quarantined. A live device destroyed while
   that wait fails in either way releases host-side state alone, and where the
   wait reports a loss releases everything (RHG4, RHI-D192). Destroying
   between the loss and the drain must release no
   native object until the drain, then each once, children first (RHQ8). A heap, a texture placed in it and a view of the texture are destroyed in each of the six orders, with the drain in each gap and with and without a delayed callback: every order that destroys a parent before its child is reported (RHG4, RHV4), and every other one releases the view, the texture and the heap once each, in that order; under quarantine nothing native is released. A device destroyed after its drain with a child still alive is reported. A drain that keeps failing, with releases held by two independently owned retire queues, a texture and its slot among them: `quarantineDevice` runs no release; the next `releaseAfterDrain` on each queue runs one abandonment per held release and no completion, returns no extent to its parent and releases no native object; a second call runs nothing; the children and then the device are destroyed in order; and a later `waitIdle` that the driver would let succeed establishes no drain. The drained twin runs each completion once and no abandonment (RHQ10, RHQ12, RHQ15, RHM10). A presenter destroyed on a live device while its consuming submission's observation keeps failing marks the device lost and quarantined: admission closes, the private point is never waited for, and the presenter, the device's children and the device are destroyed releasing only host-side state; the same with a second presenter alive, whose window, like the first, stays alive for the rest of the process and is replaced by a new window on a new device (RHW7, RHW9, RHG4). Host quiescence (RHQ16): a waiter
   paused after the driver returns, and a native callback paused before it
   publishes its status, are each raced against a destroy, a failed drain
   and quarantine; no released host state may be touched, and each admitted
   wait must return exactly once. On a model of the Metal backend, the
   feedback of every commit is delivered while the signal of an empty
   submission's point is still to run, and again while a present's drawable
   signal is: the drain must not be established until the queue's completion
   event passes each (RHB17). It cannot show what
   a real GPU hang does, nor that a driver's drain is complete.
9. **The programmer-error corpus** (planned). One program per error RHV4
   lists, each with a correct twin differing only in that error. The debug
   mode must flag the error once and the twin never. Each program does all
   that the other requirements ask of the command under test, so that the
   error stands alone: its textures are initialized and its barriers recorded,
   a draw is inside a pass and after a `bindPso` there of a PSO with that
   pass's targets, a dispatch is outside any and after its own `bindPso`,
   every range is aligned and as long as the counts ask, and one
   `endRenderPass` ends whatever pass was begun. A row that departs from this
   says so. Covers RHV4, RHC4, RHM4 and RHS2. Among them, on a compute-only
   queue, a copy from memory
   to a depth texture and one back, and a timestamp at the fragment
   stage, each captured and never submitted, its native recording rejected by
   validation in a layer probe (section 1); the twins, the colour copies and a
   timestamp
   at the compute stage, are clean (RHC8, RHC10). On a general queue, a
   timestamp at the compute stage inside a render pass is flagged, and its
   twin at the fragment stage is clean; outside one, a timestamp at `host`, at
   no stage and at two stages are each flagged, and the twin at `allCommands`
   is clean. So they are where the queue has no valid bits, and a stage that
   breaks two rules, `host` inside a render pass, is one error (RHI-D245). On a
   general queue of a device whose mesh shading the test hides, a timestamp at
   `mesh` and one at `task`, outside a render pass, are each flagged once, with valid
   bits and without; where a device offers them, both are clean (RHI-D247). A
   second timestamp in one slot is flagged, and its twins, one in
   another slot and one in the same slot after the pool's reset, are clean. One in
   the slot after the pool's last, counted in the slots the pool was asked for, is
   flagged, and its twin in the last is clean. On a
   device with mesh shading a `draw` with a mesh PSO bound and a `drawMesh` with a
   vertex one are each flagged, in the model, no native call made (RHC4, RHI-D245).
   So is a draw whose PSO has one colour target more than the pass, one less, one
   of another format, a depth-stencil format where the pass has no such attachment,
   and none where it has one; the PSO of the pass's own formats is clean (RHI-D248).
   One with other targets and of the wrong kind as well, on a device with mesh
   shading, is two errors. A pass with one mip level and slice in two colour slots,
   through one view and through two, is flagged, and its twin with array layer 1
   of a 2D array in the second is clean. A pass with depth planes 0 and 1 of mip
   1 of an 8×8×4 texture in two slots is flagged too, and its twin with plane 0
   of two mip levels, its area the smaller one's, is clean; where no device
   reports 3D colour targets, in the model (RHC3, RHI-D253). A pass begun inside
   another, an `endRenderPass` outside any and
   an `end` with a pass open, a segment that suspends included, are each one error,
   and a pass of nine colour attachments begun inside another, or on a compute-only
   queue, is two, with command space left and without. After a first
   `beginRenderPass` that fails, its `endRenderPass` and the `end` add none
   (RHC3, RHC10, RHI-D250, RHI-D251). With two devices, each of these is one
   error, captured and run on no driver, and its twin with an object of the
   recording's device is clean: a pass that attaches a live view of the other
   one's, a `bindPso`, a `setDepthStencil`, a copy from its texture and, in the
   model, a descriptor's write of its texture and a copy of slots between the
   two devices' heaps. The pass with that view and nine colour attachments is
   two, and with two such views, of different subresources, one (RHG1,
   RHI-D256). A command of each kind that names an object is given a null one:
   each is one error, and a setter outside a pass two, the place's being the
   other; a pass with colour attachments and a null depth-stencil view is
   clean (RHC3). A direct draw of three
   16-bit indices in a range of six bytes is clean with a first index of 0 and
   flagged with 1, and with 2^32 − 1; an indirect one over the same range, its
   record in `gpuOnly` memory written by a dispatch with either first index,
   is clean both times, in the model. So is a draw of two such records over
   those six bytes, the first taking all three indices and the second with a
   first index, a count of indices and one of instances of (7, 0, 1) or (0, 4,
   0): the debug mode reports nothing, and the model of the commands
   classifies the record as the program's error, as it does a dispatch's
   record of (0, 65,536, 1); with (3, 0, 1) and (0, 3, 0) in the second the
   draw is correct (RHC6, RHI-D270). An indexed indirect draw of one record
   has an argument range of 19 bytes flagged and of 20 clean. A stride of 12
   for a 16-byte record, a range one byte short for two records, an argument
   range off 4, 65,536 records, a dispatch of
   65,536 workgroups in one dimension, a first vertex of 2^32 − 1 with two
   vertices, a range in no heap, a copy to a texture without the usage and a
   draw that reads a declared slot with no heap set are each flagged, and their
   twins one step inside are clean, as is a copy of no slots at a heap's end
   (RHG1, RHC6, RHC7, RHD7, RHI-D257, RHI-D260). _Empty commands:_ a draw of
   no vertices
   and one of no instances, an indexed draw of no indices with an empty index
   range and one of no instances, a dispatch and, on a device with mesh
   shading, a `drawMesh` with a zero in each dimension in turn, an indirect
   draw of no records, its argument range
   empty, and a copy between two empty ranges are each clean. Each is one
   error with one fault: a draw outside any pass, a compute PSO bound before
   it, a dispatch and a copy inside one, the dispatch's PSO bound before the
   pass, a draw in a pass and a dispatch with no PSO bound in the recording, a
   draw with a PSO of other targets, a draw and a dispatch with a null root
   that the PSO reads, and an indirect draw with a stride of 12. Over an
   aligned index range of no bytes, the first index, the indices and the
   instances of a direct draw being (7, 0, 1) and (0, 3, 0) are clean and (0,
   3, 1) is one error, the range's; at an odd address the first two are each
   one error, for the alignment (RHG1, RHC6, RHI-D259, RHI-D267). A
   viewport that is the render area exactly is clean, and one that
   starts one sixteenth of a texel outside each edge in turn, one wider than
   the area, one of zero or negative width or height, one with a NaN or an
   infinity in any field and one whose depths are out of order are each
   flagged, in the model, no native call made (RHG13, RHI-D126). A time read
   back is checked to be this submission's or absent, never for the stage it
   fell in (RHC8, RHV4,
   RHI-D113). A
   texture never
   initialized is flagged once, as an API error, at each first use apart: a
   sampled read, a storage write, a full and a partial copy to it, a copy from
   it, a blit, and a render pass that loads, clears or discards it; the twins
   initialize it and add the barrier that follows (RHM8, RHI-D108). A render
   pass whose beginning needs more than the pool's reservation has left, with
   a draw in it and, after it, a copy from a texture with no live view that
   nothing else names, is clean, `end` returning `outOfMemory`, and so is the
   texture's destruction before the pool's reset; with the copy recorded
   before that pass instead, the same destruction is one API error. A nearest
   blit from `r32Uint` to `rgba8Unorm` is flagged once, at the blit, where it
   is the first failure of its recording, `end` returning `invalidArgument`,
   and not at all where a valid command has already failed for want of
   reservation, `end` then returning `outOfMemory` (RHC11, RHG7, RHG11,
   RHI-D151, RHI-D155). The errors
   that need a presenter — RHW1's, RHW2's, RHW6's and RHW7's in RHV4's list,
   and `releaseParkedPresenters` as a quiesced operation — run from R5, every
   other one from R3. On a
   device lost by injection, a PSO that only a recorded command buffer uses,
   and one that only a pending submission uses, are destroyed clean; the same
   on a live device is flagged, and a texture destroyed before its view is
   flagged on both (RHG4, RHV4). With a `submit` paused after its native call,
   its point observed by another thread, a reset of its pool and a destruction
   of its timeline, of a timeline it only waits for and of its pool are each
   flagged once, and clean once it has returned; so is a timeline destroyed
   while a thread waits for it, and one destroyed while a retire queue holds a
   release at one of its points (RHV4, RHI-D128).
10. **Fault injection** (in part). A backend hook makes the next native
    object creation fail: a view or sampler for a descriptor write, a heap
    past the live-heap limit, a depth-stencil state at its creation. The
    caller must see `outOfMemory` from the write and the heap, null from the
    state (RHD3, RHM5, RHP7), and unchanged state. A heap's, a texture heap's,
    a timeline's and a command pool's creation answered with
    `VK_ERROR_UNKNOWN` gives an empty heap with `driverError` or null, a
    report to the callback and a live device, whose next creation succeeds; a
    memory failure gives `outOfMemory` in the heap (RHG1, RHM1, RHI-D189).
    Failures inside a recording
    poison it with the value RHC11 names, and failures at each step of a
    submission
    give the outcome RHQ14 names. Each exit of RHW9's table is injected,
    a repeated cleanup failure and a failed fence reset included, with the signal cycles, waits,
    releases and fence arms counted: progress resumes or the presenter is
    quarantined. A reset that fails for memory rejects the submission with
    `outOfMemory` and the lease held, and one that fails in any other way
    loses the device (RHW9); a
    cleanup failure followed by a paused acquire makes no native call, and
    the next acquire that is not paused retries only the failed step on entry;
    the swapchain being the same throughout, and a discarded image the one
    that puts the presenter past its bound, it waits for that image's
    consuming point within the acquire's timeout and, the point reached,
    releases the image before requesting another, which stays done whatever
    that acquire returns, while an image presented and awaiting its present
    fence does not count as held (RHW2); a presenter
    destroyed on a live device with a cleanup still refused for memory, or
    with a step that has an unmapped result, marks the device lost and
    quarantined; no semaphore is waited for twice and no unarmed
    fence is waited for. Each acquire result of RHW2 is injected —
    suboptimal, timeout, out of date, surface lost, out of memory and loss —
    with one consumer counted per acquisition; on a swapchain whose image
    count equals the surface's minimum, a discarded image whose consuming
    submission is rejected once makes the next acquire retry it before
    requesting an image, and one more held image makes it return `timeout`
    without a native acquire. Covers RHG1, RHD3, RHM5, RHP7, RHC11, RHQ14,
    RHW2 and RHW9.
11. **Binary mismatch** (in part). PSO creation from a binary of each other
    path, from a truncated binary, and with a stated workgroup size that
    differs from the module's: a binary of another container, a truncated one,
    and a module declaring one of the capabilities its path forbids, each in
    turn, must give null (RHP1). The report names a capability the module
    declares and its path forbids, the selected path and, on the heap path, the
    feature left off: for a module built for the other path, for a heap-path
    module with `RuntimeDescriptorArray` added and nothing else changed, for one
    with `DescriptorHeapEXT` and `SampledImageArrayNonUniformIndexing`, and for
    one that declares two forbidden ones, where it names either (RHI-D240). Null
    too must be given for a stated workgroup size that differs from the one the
    binary records, for one whose width alone is stated, for a module whose
    size is a specialization constant, stated and not, and, with
    `unsupported`, for one whose workgroup is wider than the device takes,
    each of a compute, a mesh and a task stage in turn where the device has
    them; unstated, the size is the binary's. On Metal every stage with
    workgroups left unstated in turn, the others stated, gives null with
    `invalidArgument`, and a PSO of each with its size stated, unequal ones
    for the task and the mesh stage, writes one element for each invocation of
    one workgroup, as many as stated, the one task workgroup asking for one
    mesh workgroup and the two totals counted apart (RHP4, RHI-D263). A raster
    PSO with no
    fragment stage fails with
    `invalidArgument` (RHP5), each description otherwise without fault. One with a
    mesh stage on a device that lacks mesh shading and no fragment stage gives
    either that value or `unsupported` (RHG1, RHI-D241); nothing may crash. A Metal workgroup mismatch,
    which the binary does not record, is out of reach. Covers RHP1, RHP2, RHP4,
    RHP5 and RHP9.
12. **Callback and concurrency probes** (in part). A diagnostic callback that
    records its thread and attempts to re-enter the library under a debug
    check (RHG2). Recording from one pool per thread while other threads
    create and destroy objects, under ThreadSanitizer and the validation
    layer's thread checks (RHG3). Two queues submitting at once with one
    injected memory failure on the Nth submission, which must be rejected with
    `outOfMemory` exactly once; a
    loss injected while another thread waits without a timeout, which must
    return `deviceLost` (RHQ5); heaps created and destroyed while another
    thread resolves ranges of an unrelated live heap.
13. **Pipeline state scenes** (in part). A strip and a list drawing the same
    quads to identical pixels; a blend-constant erase against a two-PSO
    reference; depth and stencil states switched per draw against the same
    states as separate PSOs. Covers RHP5–RHP7.
14. **Retire-queue scripts.** Timelines advanced by hand through fake
    queries: releases run at, and only at, their points, in the order
    RHQ10 states, and a join runs exactly the releases due. A query that
    fails, with `deviceLost` or `outOfMemory`, on one timeline must leave no
    release that already ran on another in the queue, and the collection
    returns that value. The same scripts on a real device, and on an
    injected-lost one, check RHQ12. A release offered after its `submit`
    returned and after the loss was observed is refused with `false`, its two
    actions never run by the queue, before the drain, after it and under
    quarantine, while one queued before the loss runs as RHQ12 says (RHQ10,
    RHI-D266). A retire
    call that queues a texture and two slots that name it, against a queue,
    and then a slot allocator, with room for one slot less than it needs, must
    return `false`, queue none of them and leave the texture, its views and
    both slots the
    caller's (RHM10); the leg with the slot allocator runs from R4, which
    brings it, and R2 checks the queue's own refusal with releases of the
    test's. So does this script, with one texture, a view of it that the
    program made and two slots that name it: a free of them together, after an
    observed loss and before the drain, returns `false` and leaves all four
    the program's; the same call made again after the drain, to the allocators
    and not to a retire queue, succeeds, destroys the view before the texture
    and returns both slots once; and in a run whose drain ends in quarantine
    only what was queued before the loss is abandoned, the four staying the
    program's (RHM10,
    RHI-D266). Covers RHQ10–RHQ13. Planned, but for the fake-timeline
    scripts, which T8 runs.
15. **Debug-mode overhead** (planned). P1's per-draw benchmark with the debug
    mode compiled in but not selected, against a build without it. Covers
    RHV1.

16. **Capability and selection audit.** The capability record of each
    device is compared field by field with what the native API reports
    independently (`vulkaninfo`, Metal's feature-set queries), and every
    field a backend cannot measure must be absent (RHG5). Device creation
    with the path under test forced, on a driver that lacks each of that
    path's required extensions and features in turn — the hosts' system Mesa
    lacks three, and a test hook hides the others from enumeration and from
    enabling — must fail with
    `unsupported` and name the missing one (RHG6). So must one on a Vulkan
    device whose framebuffer width or height the hook lowers to 7,680 (RHG9,
    RHI-D249). Automatic selection is
    tested apart (RHB3): with the heap path's predicates hidden and the
    emulated path's intact it selects the emulated path, with only an
    emulated predicate hidden it keeps the heap path, and with both paths
    missing a predicate it fails with `unsupported` and names every missing
    predicate of the
    best candidate. Planned, but for the
    selection half and the Vulkan paths' failures with capabilities hidden
    by `hideCapabilities`, which T1 and T12 run.
17. **Module interface audit.** `spirv-dis` and `spirv-val` of every module
    built for each Vulkan path, and the Metal library's reflection, are
    checked against that path's interface: the root's storage class,
    binding and offset, the descriptor arrays, and the capabilities allowed
    (RHP2, RHP9, RHP10). On the emulated path it follows each descriptor
    from its array through access chains, loads, sampled-image combinations
    and copies to the operand that uses the resource, and requires the
    `NonUniform` decoration there; divergent sampled, sampler and storage
    twins run, and an offline mutant that marks only the indices fails the
    audit (RHP9). The same audit compares a D module with the Slang
    module it replaces (RHP8), as P5 did by hand for buffers.
18. **Per-path conformance.** Oracles 1 to 4 run on every path a backend
    offers: the functional tests, readback, the reference canvas and the
    corpus. A path that passes them meets its mapping requirements
    (RHB1–RHB13, RHB19, RHB20) as far as behaviour shows; the platform requirements and
    the build-time selection (RHB1, RHB10, RHB14) are checked by building
    each configuration and creating a device on a platform that lacks the
    required version. On Metal a stand-in for the command queue also checks
    the waits (RHB20): it records each native call, and a native event wait
    made on it expires at once, which lets the work behind it run. A long
    first submission is followed by one that waits for its point, by an empty
    submission that does, whose own point a third waits for, by two that wait
    for a timeline's initial value alone, one of them empty, and by two, one
    of them empty, that wait for both such a value and a signalled point: no
    event wait is recorded, the library's barrier buffer stands first, once,
    in those that wait for a signalled point and is absent from the other two,
    of which the empty one commits nothing and signals its point, and no point
    is
    reached, no release run
    and no drain established before the work it covers has ended; a mutant
    that lowers a wait to an event wait lets the reader run early, so the
    check can fail. A submission that waits for a signalled point and holds
    the two segments of one suspended pass, then a copy of what they drew,
    records, where the pass is suspended natively, the commits of the barrier
    buffer, of the two segments and of the copy, in that order and with
    nothing between, and without the wait the last two alone. A backend that
    emulates the pass **may** group the same work in any calls RHB20 permits:
    the check is its order, the one barrier buffer that leads it with the wait
    and is absent without, and a feedback for each call (RHC5, RHB20,
    RHI-D140, RHI-D146). The same programs then run
    on the GPU and read back exact. Every path ran oracles 1–3; the corpus ran
    only on the Vulkan heap path,
    and the other paths' runs are planned.
19. **Declaration faults** (planned). Each corpus scenario rerun with one
    pipeline access declaration removed or narrowed: the debug mode must say
    the pipeline is undeclared, or miss exactly the hazard the declaration
    hid, and nothing else (RHV2).
20. **Validation runs.** The functional tests and the painter replay under
    each path's validation of RHV6, as T1 to T3 and T5 ran them, with a
    deliberate error per tool to show the tool is live (RHV6): one the tool
    reports while it is recorded, such as a missing barrier between two copies
    of one command buffer, which is then discarded and never submitted
    (RHI-D127). Vulkan's GPU-assisted validation and Metal Shader Validation
    report only from work that runs, so they have no such control, and the run
    records only that each was enabled; Metal API Validation has the control
    of any layer that reports while recording (RHV6).
21. **Twin agreement.** The functional tests in twin mode must give the same
    results as in address mode, and synchronization validation must report the
    two command-to-command corpus hazards in twin mode only (RHV7), while they
    are recorded and without submitting them; T6 submitted them.
22. **Present-mode refusal** (planned). A presenter asked for a present mode
    the surface does not list, read from the surface's own query, must fail
    with `unsupported` and leave no swapchain (RHW8). On Metal, over a layer
    whose device nobody has set, mailbox is refused so, and 1 and 4 drawables
    with `invalidArgument`, the layer left with no device (RHW1).

23. **Trace models** (in part). Small programs, each with a correct twin,
    run first through a CPU model of events and permitted outcomes that
    enumerates their schedules, failure edges included, and then on every
    path, with readback after an observation. Before any slice relies on a
    trace, two readers classify it independently and must agree on its
    legality, the owner of each release, the outcomes, the native cleanup
    and the expected coverage. Every trace has one eligibility record, the
    same for the slices and the oracles: the model's result for every twin,
    the correct twins' native result on each driver, or why a driver cannot
    run them (lavapipe has one queue); a broken twin is captured before the
    native call everywhere and has no native result (RHI-D127). A correct
    multi-queue trace passes natively on at least one driver with two queues
    (RADV) and through the model elsewhere. A correct twin is clean in RHV5's
    sense, expected incomplete coverage included. Every trace runs with host
    tracking selected and its host accesses announced
    ([RHV9](./debug.md#_2-the-debug-mode)), and expects no report of
    incomplete coverage unless it says so (RHI-D143):
    - **S1:** write X, barrier compute to compute, read X; remove each access
      kind in turn, the source's, the destination's and both, which leaves
      execution order without visibility: a hazard at the read; repeat as
      read then write with empty access kinds, and as two writes. Write–read
      and write–write need visibility, read–write only execution order
      (RHS1). Removing a stage while keeping an access kind that no stage left
      allows is a separate case, an API error (RHS1, RHV4). Three barriers
      from `compute` and `shaderWrite` stand side by side: to `transfer` and
      `shaderRead`, one API error on every queue; to `transfer` with no access
      kind, clean; and to `fragment` and `shaderRead` on a compute-only queue,
      clean, though both it and the first end with the same effective access
      kinds, none (RHI-D261). So is one to `host` and `hostRead`, and one to
      `allCommands` and `hostRead` is an error.
    - **S2:** a dispatch writes a root, indices and indirect arguments, a
      barrier makes them visible to the shader, index and indirect stages,
      and a draw consumes them: clean, with one incomplete-coverage report
      for the draw's PSO, whose root the GPU wrote, for what the draw
      reaches through that root; its direct reads of the root's declared
      ranges stay exact (RHV2). Omit each destination in
      turn, each with its own expected report beside that coverage: without
      the shader destination, a hazard at the draw's read of the root's
      declared ranges (RHV2); without the index destination, a hazard at the
      index fetch; without the indirect destination, a hazard at the
      indirect fetch (RHS1, RHC6). Three roots more: one the same
      submission's dispatch generates in a `gpuOnly` heap, for which the
      replay captures its address, declared spans, stages and provenance
      before the native call and reads none of its bytes, its direct reads
      exact and what it reaches incomplete coverage; an unchanged root the
      host wrote, exact throughout; and a host root rewritten after an
      observation made while `submit` is still in the driver, for which the
      replay keeps the bytes it captured before the native call (RHC2,
      RHV3, RHI-D73).
    - **S3:** every case starts with no earlier submission on any of its
      queues, so a negative inherits no wait. On three queues: A on queue 0
      writes X; B on queue 1 waits for A; C on queue 0, which records no
      barrier before its read (the one to `host` for the readback follows it,
      RHS3), waits for B and reads X: ordered, through B's wait for A.
      Without C's wait: a hazard, since queue order alone orders nothing and
      B's wait reaches only queue 1 (RHS5). The same with an unrelated D on
      queue 2 that waits for A: still a hazard, since D's wait reaches only
      queue 2 (RHI-D104). On two queues: B1 on queue 0 writes X and signals
      (T, 3), B2 on queue 0 signals (T, 5) without waiting, and C on queue 1
      waits for (T, 5) and reads X: that is ordered (RHS5, RHQ4). With C on
      queue 0 instead, waiting for nothing and beginning with a barrier from
      B1's write to its read: ordered, since the barrier reaches back to B1
      (RHS5, RHI-D68); without the barrier, a hazard; the same C on queue 1
      with only the barrier, a hazard. Across queues, A on queue 0 writes X, E
      on queue 1 waits for A's point, and F, queue 1's next submission,
      touches X with no barrier:
      ordered, since a wait reaches every later submission to its queue; the
      same with the wait made one submission earlier, in an empty submission:
      ordered; with no wait: a hazard (RHS5, RHI-D70). The prefix twin: A on
      queue 0 writes X and signals (T, 1), an empty submission on queue 0 then
      signals (U, 1) without a wait, and C on queue 1 waits for (U, 1) and
      reads X: ordered, since a signal covers every
      earlier submission on its queue; C waiting for nothing: a hazard
      (RHS5, RHI-D75).
    - **S4:** record the reader first on another thread, then submit writer,
      barrier and reader; narrow the barrier's destination to the vertex
      stage while a fragment shader reads (RHQ2, RHS1).
    - **S5:** two workgroups of 64 lanes take output elements by a 32-bit
      atomic fetch-add, and the results must be a permutation of 0–127.
      Plain and mixed increments of one word, and a relaxed flag publishing
      a payload, are classified illegal by the model and never executed
      (RHP12, commands section 2).
    - **L1:** the old texture has one subresource, filled by one full upload
      that a barrier orders after the initialization; a barrier orders both
      readers after the upload. This setup is one submission on queue 0,
      ordered by its barriers alone; a reader on another queue waits for its
      point. One of two readers delayed, a third recording discarded, a
      texture retired together with its slot and a slot copied from that
      one (RHD5), all three by one call, which takes a render view the program
      made of that texture too, then the offset and the slot reused: the
      latest use wins, and no old incarnation samples new
      data (RHG7, RHQ10, RHM10). The collection destroys the view, then the
      texture, and an `allocate` that collects by itself, with no collection
      of the retire queue before it, does the same (RHM10, RHI-D129). In the
      first case both readers are on queue 0, and so is the
      new texture's initialization, which begins with a barrier from their
      reads to its write, its `afterAccess` naming `transferWrite`, so that
      the upload's write is visible to it through the chain: clean. Without
      that barrier, a hazard against each reader and one against the upload,
      since an observation orders no device work and a read subsumes no write;
      none against the old initialization, which the upload subsumed (RHM9,
      RHS5, RHV3). In the
      second, the delayed reader is on queue 1. Its texture is retired at the
      point of a join submission on queue 0 that waits for both readers'
      points, since each retiring allocator has one timeline (RAL10), and the
      new texture's initialization, on queue 2, which has made no wait before,
      waits for the point the texture allocator returns with the placement:
      clean. Without that wait it is a hazard against each reader and against
      the upload, whatever the CPU observed (RHS5, RAL10). The same
      initialization on queue 0 after
      the join, waiting for nothing itself, is clean, since the join's own
      waits reach every later submission to its queue (RHS5, RHI-D129). Both
      are run with the old
      texture's point observed, its release collected and the texture
      destroyed, its heap kept, before the new texture is placed over its
      bytes: the history of those bytes outlives the texture (RHV3). The
      control places the new texture in a heap made after the old one was
      destroyed, and is clean without a wait (RHI-D107). L1 needs the retiring
      slot allocator and
      runs from R4.
    - **L2:** a late read of an old texture on another queue, then a new
      texture initialized over part of its placement; vary the offset, the
      heap and the wait (RHM8, RHM9); in one variant the CPU
      observes the old texture's point before the new initialization is
      submitted and the initialization waits for nothing: a hazard, since an
      observation orders no device work (RHQ4, RHS5); its twin waits for
      that point and is legal.
    - **L3:** a submission W1 on one queue writes X and signals (T, 1);
      the CPU observes it, returns X's range to an arena, allocates Y over the
      same bytes, and a submission on another queue writes Y, waiting for
      (T, 1), T kept alive until that submission is observed complete:
      legal, natively on two queues, and clean under synchronization
      validation (RHS5, RHG7). Without the wait, L3 runs as three fixtures,
      each cell recording the first error and, apart, the first diagnostic
      the debug mode can give, with a rejected second `submit` retried and
      with the replay delayed until after the observations. _Reuse:_ the
      return, the allocation of Y and the second `submit`, W2, follow one
      fixed successful observation of (T, 1): W2's write of Y is the first
      error, a hazard. _Device order:_ on an
      unchanged allocation, with no return, W2 writes X without a wait
      while further observations vary — made before W2's `submit` begins,
      while it is in progress and after it is accepted; a query, a
      successful wait, a timeout, a query below the point, a point of an
      unrelated timeline and a wait that fails for memory: each cell is a
      hazard at W2, since an observation orders no device work (RHQ4,
      RHV3). _Host certificate:_ the sole observation varies, no W2 is
      submitted, and the CPU writes X's bytes or returns X's range: after a query or a successful
      wait that reached the point, clean; after a timeout, a query below
      the point, an unrelated point or a failed wait, the write or the
      return is itself the first error, though a return to a private arena
      the debug mode does not see is first diagnosed at a later use, if at
      all (RHS4, RHV9, RHG7). The same reuse on the first queue, ordered by
      a barrier from the write's stage and kind to Y's, is legal without a
      wait (RHS5, RHI-D68). W1 writes X, the CPU observes (T, 1) and
      overwrites X, and a submission on another queue reads X: it still
      waits for (T, 1), since the host's write orders no device access,
      and without that wait it is a hazard against W1's write (RHS5). Through a retiring allocator (RAL10),
      the second `submit` lists the point the allocator returns with Y, one
      of its one timeline, and is clean; with the held point replaced by a
      later point of the same timeline it is clean too, the allocator
      keeping the timeline alive while it holds points on it (RHI-D67). A
      rejected `submit` orders nothing: the second writer's retry must
      itself wait for (T, 1), and without the wait it is a hazard. A draw reads slot S
      naming A; S is rewritten to B before the submission and A destroyed:
      legal. Destroying B instead before the submission invalidates S, and
      the error is the submission of the draw that reads it (RHD8, RHV4);
      destroying B and discarding the recording is legal; destroying B
      after the submission is accepted and before it is observed complete
      is itself the error (RHG4, RHG7, RHC2, RHI-D19). An unchanged live
      range written by submissions on two queues with no wait between them
      is a hazard, and a pointer the GPU wrote and a later draw follows is
      incomplete coverage. The debug mode's replay, delayed until after the
      observation, gives the same results. A draw or copy ordered after W1 (by a
      wait, or on W1's queue by a barrier) that reads X's earlier value
      through a view or address the program created before X's range is returned to the arena
      and has not destroyed, sees W1's values and is clean when the return
      waits for the read's own point, by observing it first or through a
      retire queue; once the range is returned, the same read is a use the
      return did not wait for, outside the contract (RHG7, RHI-D50). With
      nothing waiting for T, T destroyed once (T, 1) is seen and the
      `submit` that signalled it has returned, its submission having also
      signalled a semaphore of the library's own, such as a presenter's
      render-finished semaphore: legal for the program, and no native
      destruction of T precedes that semaphore's signal (RHQ4, RHI-D57);
      the semaphore held back after T is reached exists only in the model,
      since a native batch cannot be held. With W1's `submit` held after its
      native call (RHQ9) while another thread has seen (T, 1), a dependent
      submission W2 that thread makes to another queue than W1's, waiting for
      (T, 1), finds W1's effects in the
      replay, which entered them before the native call, and is clean; a reset
      of W1's pool, or a destruction of T, made before W1's `submit` returns
      is a programmer error, reported once as an API error at the reset or the
      destruction, though no submission is pending any more (RHC1, RHG7,
      RHQ16, RHV3, RHV4, RHI-D72, RHI-D128). After it
      returns, resetting W1's pool is legal, and destroying T is still a
      programmer error while the dependent submission, W2, which names T only
      in its wait, is in its `submit` call or not yet observed complete,
      though T's point was reached long before. Destroying T is legal once the
      `submit` of every submission that names T, in a signal or a wait, has
      returned and each of them has been observed complete, with no other
      holder of RHG7 left. Three negatives destroy T after W1 returns: while
      W2 is in its `submit` and not observed complete, once that call has
      returned but W2 is not observed complete, and once another thread has
      observed W2 complete but its `submit` has not returned. Each gives one
      API error at the destruction, the first too, where two holds apply, and
      the twin that waits for both is clean (RHG7, RHQ16, RHV4, RHI-D104,
      RHI-D128).
    - **F1:** inject each failure of a submission — before reservation, in
      the driver's submit, after acceptance, in later feedback — and of a
      present — acquire, submit, fence reset, a borrow not ready, present —
      each also raced with a cancellation; the outcome, the pending uses, the
      fence states and the native destructions must match the model (RHQ14,
      RHQ11, RHW9). The fence reset is injected with each result Vulkan lists,
      each crossed with no cancellation, with one requested before the present
      call whose admission closes only after the call was admitted, and with
      one during and after the call (RHI-D110). A cancellation that has closed
      the job's admission before the call is a case of its own, with no result
      to cross: the job makes no present call (RHQ11), no reset runs and no
      frame is submitted, there is no outcome, and the program discards the
      lease, which the presenter consumes outside the job (RHW9, RHI-D136).
      Success: the native submission is made and
      the outcomes are RHQ14's and RHW9's. Each is made with a ready borrow
      and with none, which changes only a success's presentation, to not
      attempted, and the cleanup that follows from it, and each again with the
      fence unsignalled from the start, after an earlier reset whose
      submission was rejected: the reset is called every time, but never in a
      present whose submission fails at a reservation, which comes first. A
      memory failure (`VK_ERROR_OUT_OF_DEVICE_MEMORY`): no native submission,
      the
      submission
      rejected with `outOfMemory`, the presentation not attempted, the
      lease held and no fence armed; the retry succeeds, and under a
      cancellation the job does not retry and the lease is discarded.
      `VK_ERROR_UNKNOWN`, `VK_ERROR_VALIDATION_FAILED` or any other result: no
      native submission, the submission uncertain, the device and the
      presentation lost, the lease invalid and no fence armed, under a
      cancellation too, whose join returns `deviceLost` (RHQ11, RHQ12). A loss
      observed on another queue while a `submit`
      is paused before its reservation, the reservation then failing, gives
      rejected and no consumed point; paused past its reservations, the
      fixture forcing the call to return `deviceLost` without entering the
      native call, uncertain, and in a second variant letting it enter. Each
      native result — success, a memory failure, loss and an unmapped error
      — is crossed with no loss, a loss observed before the native call and
      one observed during it: a memory failure is rejected with no consumed
      point in every column, an unmapped error is uncertain and marks the
      device lost, and each cell publishes one outcome, which never changes,
      cancellation included (RHQ14, RHQ16, RHI-D32). In the column of a
      loss observed before the native call, the fixture forces the branch:
      entered, success is accepted and a memory failure rejected; not
      entered, either is uncertain. A query that finds the point reached
      while the `submit` is still in the driver, its outcome unpublished, is
      crossed with a successful return, a failure after acceptance and a
      failure in later feedback, each also with the driver's memory failure in
      the model: in every cell `submit` returns `none`, and a failure after
      the query marks the device lost as a loss after acceptance, never
      uncertain or rejected; on a failure the call compares its point with the
      maximum of attempted observations, without calling the driver (RHQ14,
      RHI-D62). The race is enumerated too, over every order of its four
      sequentially consistent operations, the query's raise and its read
      of the mark, the `submit`'s mark and its read of the maximum: a query in progress, which has
      read the point reached, then the `submit`'s failure, then the query's
      return; the query returns `deviceLost` or the `submit` returns
      `none`, never a reached point with an uncertain outcome, and both
      together, the query lost and the `submit` accepted, is a permitted
      conservative cell; a mutant that compares before it marks gives the
      forbidden pair (RHQ5, RHQ14); the slots the draw reaches are read before the native
      call, so a slot the host rewrites after the query leaves the replay
      unchanged (RHC2). A native wait injected to return success while the
      counter, read after it, is below the point — no driver has been seen
      doing so — marks the device lost and returns `deviceLost`, at each
      placement of the loss mark against the `submit` the wait races: it is
      no observation, so it makes no `submit` accepted, runs no completion
      of the retire queue and certifies nothing to the host; its control,
      a success with the counter at the point, is an observation; and a
      present fence signalled after an injected loss still returns its
      image (RHQ4, RHQ5, RHB18, RHW9, RHI-D81). A `vkDeviceWaitIdle`
      injected to succeed while a timeline's counter is below its last
      accepted value, and a counter read injected above every value handed
      to the driver, at a wait, a query and `waitIdle`, each, on a device with
      no presenter, mark the device lost and return `deviceLost`, `waitIdle`
      after one native wait; their controls are observations. A `waitIdle` of
      a live device whose native wait fails for memory, or with an unmapped
      result, returns `outOfMemory` or `driverError`, and the next `submit` is
      accepted (RHQ6, RHI-D182). A
      query races a `submit` on a healthy device, over every order of the
      `submit`'s record of the bound and its native call against the
      query's read of the counter and its load of the bound, the two loads
      and the record and the call each enumerated in both orders unless a
      fence separates them, since a weakly ordered host may reorder them:
      with the bound loaded after the counter and both fences, no order
      marks the device lost; a mutant that loads it first does, and so do
      one without the reader's fence and one without the writer's over a
      native submit that contains no barrier, so the check can fail
      (RHB18, RHI-D87). The race, the handshake and the maximum are written
      over `sparkles.base.sync`'s platform policy and explored on its
      interleaving model (`ModelPlatform`), at a preemption bound
      (`preemptionBound` of `ModelOptions`) no less than the scenario's
      number of steps that can be preempted, stated in the fixture; each
      mutant **must** fail at the bound the real run uses, and one that
      holds there fails the fixture (RHI-D91); the real run **must**
      report its search complete (`complete` of `ModelReport`), and one
      that stops at its execution limit (`maxExecutions`), which the
      explorer reports incomplete without a failure, fails the fixture
      (RHI-D100); that search **must** be exhaustive
      (`Strategy.exhaustive`, the default `strategy` of `ModelOptions`),
      since a randomized (PCT) run also reports itself complete when its
      runs finish (RHI-D101); for the handshake, all sequentially
      consistent, the model is exact, but for the bound the
      scenario enumerates the reorderable pairs itself, since the model's
      sequentially consistent load reads the latest store and it models no
      fence. A litmus test in the style of that library's oracle 9 runs the
      bound's two sides over its native platform and its weakened one
      (`WeakPlatform`), and a variant without the reader's fence, millions
      of times on arm64, where the weakened platform and the variant
      without the reader's fence **must** lose a healthy device and the
      real one none; a variant without the writer's fence is run and its
      count recorded, since no Arm host tried has shown that gap (RHI-D87),
      and the model's enumeration is what refuses it; x86-64 runs as a
      control (RHQ14, RHI-D89). A counter read
      injected above every value handed to the driver, during a `submit`
      that fails for memory, raises no maximum: in every order the
      `submit` is rejected or uncertain, never `none`, and RHQ14's
      guarantee between the query and the `submit` still holds; a mutant
      that raises the maximum by the rejected value returns `none` (RHQ14,
      RHB18, RHI-D85). A present fence signalled by an injected loss while the frame's point is
      unobserved releases no native state of the presenter before the
      drain (RHQ4, RHQ6, RHB18, RHW5, RHW9). A presenter destroyed on a live device
      while another thread observes the loss, before it releases native
      state, and one destroyed just after the observation, both park their
      native state and neither is an error (RHW7, RHI-D39). The loss is also
      observed at each position of a destruction — before its cleanup, during
      it, between cleanup and native release, during native release and after
      it — and each presenter is wholly parked or wholly released, parked
      exactly when the loss was observed before its native release began,
      and its destruction reports which; one whose native release began
      before the observation completes it, under quarantine too. A
      presenter destroyed after the drain with a cleanup step outstanding, and
      a ready borrow, releases and reports that it released; one destroyed on
      a device that
      `quarantineDevice` or another presenter has already quarantined,
      before its native release begins, reports that it retained its state
      (RHW7, RHW9, RHI-D47). A presenter reattached after the drain releases
      its old swapchain, then its surface, before creating the new ones;
      with the surface's creation failing, and in a second variant the
      swapchain's after the new surface exists, releasing that surface, it
      is left detached with no native state
      and its window alive, its acquire returns `deviceLost` without a native call, and a
      second reattachment succeeds; a detached presenter destroyed reports
      released. The release order runs natively on lavapipe under Weston,
      two devices standing in for the old and the new, the old one not
      lost, so the run checks only the window system's rule (RHW7,
      RHI-D53).
      The submission half
      runs from R2, the present half from R5.
    - **F2:** a release that calls its retire queue under the debug mode; a
      collection whose second timeline's query fails, then a loss, with the
      drain established in one variant, which completes the held releases,
      and the device quarantined in another, which abandons them (RHQ10,
      RHQ12, RHQ15). On fibers of `sparkles:event-horizon`: a view, its
      texture and the texture's heap are retired on one timeline at 1, 2
      and 3; a first fiber collects at 2, and the view's completion waits
      for a program's `sparkles.base.sync` `Mutex` that another thread
      holds, while a second fiber of the same thread joins 3; the join does
      not enter until the collection has left, so the heap is released
      after its texture, the join returns with every reached release run,
      and the debug mode reports no release calling its queue; and a
      completion that suspends its fiber is reported by a build with
      assertions (RHG3, RHG4, RHQ10, RHQ11, RHI-D97).
    - **P1:** two windows on one device, an independent resize and pause, a
      repeated image index, a lost surface, a borrow not ready and a rebuild:
      no stale lease, no unwaited semaphore, the other window survives, and
      a paused acquire makes no native call; the same image index
      reacquired gets a new serial, and a recorded use of the old lease is
      reported; a present given a borrow that is not ready, whose consuming
      submission is then rejected,
      followed by a pause, leaves the cleanup outstanding until the next
      acquire that is not paused, and one whose consuming submission is
      accepted at once leaves only the image's return, which waits for a later
      presenter call with a ready borrow, after an observation of that
      submission's point, which P1 includes; an acquire whose resubmission of
      a rejected one is refused for memory again, with an image free and its
      budget unspent, returns `outOfMemory` and requests no image, and the
      next call submits it once more, is accepted and leaves no later call to:
      in three runs an acquire, a discard, and the present, with a ready
      borrow, of a lease held since before, which is enqueued; a present whose
      own submission is rejected submits it not; a discard whose own consuming
      submission is refused for memory returns `none`, its lease ended and the
      callback told, and submits no older one (RHW9, RHI-D180); a discard
      whose consuming submission the driver accepts, and in a second run
      refuses for memory, returns `none`, its lease ended, where another
      thread marks the loss while the driver has the submission, and the drain
      submits a batch for it in the second run alone (RHW7, RHW9, RHI-D201);
      with two
      discarded leases, A and B, whose consuming submissions were both
      rejected, an acquire whose first resubmission, A's, is refused returns
      `outOfMemory` without trying B's, and a destruction given no borrow
      where one is required, made next, leaves two batches to the drain (RHW9,
      RHI-D181);
      both presenters run
      on the connection's owner thread, and a call from another thread is
      refused with `invalidArgument` before any native call, on a lost device
      too, where it is not `deviceLost`; on the owner thread of a device whose
      loss has been observed, marked at once by the test (RHQ9), an acquire
      for a window with no area, one where the program's leases had reached
      the bound before the loss and one in the recovery of RHW5 each return
      `deviceLost` and not `paused` or `timeout`, and make no native call
      (RHW6, RHI-D147); a second presenter created
      for a window whose presenter is attached, detached, parked or retained is
      refused with `invalidArgument` and reported by the debug mode, and
      one created after the old presenter's state is released succeeds (RHW1).
      While window X's presenter draws, one is made for window Y, in the
      model: with `VK_ERROR_NATIVE_WINDOW_IN_USE_KHR` from the surface's
      creation, and in a second run from the swapchain's, it is refused with
      `invalidArgument`, a report to the callback and no API error, the device
      live; with a memory failure, a lost surface,
      `VK_ERROR_DEVICE_LOST` and `VK_ERROR_UNKNOWN` at each native call of the
      creation that can give it, in turn, it returns `outOfMemory`, surface
      lost and twice `deviceLost`, only the last two marking the device lost.
      Each time what Y had made is released once, a
      second presenter for Y is no duplicate, and but for the lost device X's
      next acquire and present succeed. A reattachment answered with each of
      these returns the same, leaves the presenter detached, and a later one
      succeeds, on a third device where the second was lost; one refused for a
      missing predicate returns `unsupported` and detaches it too, while one
      whose first reservation fails returns `outOfMemory` with nothing
      released, the presenter still attached, also where another thread marks
      the loss of the new device before that failure, which a later
      reattachment to it meets as `deviceLost`; a presenter already detached
      stays so after that failure (RHW1, RHW7, RHW9, RHI-D185, RHI-D201). A
      rebuild answered with each at each of its native calls returns as RHW1's
      table says. With a creation, a reattachment and a rebuild for a new
      extent held before the new swapchain's images are read, another thread
      marks the loss of the device the presenter is being made on, and in a
      second run quarantines that device too; the
      reading then fails for memory, and in a third run succeeds. Each call
      returns `deviceLost`, and the new swapchain is destroyed once inside it,
      then the surface where that call made it; the presenter reattached is
      detached, and the one rebuilt keeps its old swapchain and surface until
      the drain, or for the rest of the process. A rebuild whose images'
      reading gives `VK_ERROR_UNKNOWN` does the same with no other thread, and
      one for a new extent whose first reservation fails while another thread
      marks the loss returns `deviceLost` too, with nothing released (RHW1,
      RHQ15, RHI-D192,
      RHI-D207). A loss marked between two of a cleanup's
      submissions leaves the second unmade: the acquire returns `deviceLost`,
      an enqueued present and a discard keep their results, and a destruction
      parks, or retains where the other thread quarantined (RHW9, RHI-D192).
      An acquire may destroy two swapchains of a lost surface, the older one
      leased from before and the newer one never, its first native acquire
      having found the surface lost; none came before the older lease ended. A
      loss followed at once by a quarantine, marked after the older one's
      destruction and before the reading that follows it, leaves the newer one
      and the
      surface for the rest of the process; so it does marked inside the older
      one's, before its last native call, or between the reading before it and
      its first, and the older one completes; marked after the second it
      leaves only the surface, and inside the surface's own release neither
      swapchain nor surface, no other surface being made. After that last run,
      with the loss alone, a destruction before the drain, and in a second run
      one after it given no ready borrow where one is required, reports
      parked, and another presenter for the window is refused as a duplicate
      until `releaseParkedPresenters` has returned `none` for that window's
      connection after the drain; then it is made on a live device. After the
      drain and with a ready borrow, or where none is required, the
      destruction reports released, and under quarantine retained
      (RHW1, RHW7, RHI-D210). With the loss alone the same objects are
      released after the drain. Where two swapchains were retired by rebuilds
      and a third, no lease of it held, is usable with an image ready, a loss
      marked likewise leaves the newer, and one inside the last leaves
      neither;
      no image is requested, and the drain submits no batch. Each time the
      acquire returns `deviceLost` (RHW2, RHW9, RHQ15, RHI-D200, RHI-D204,
      RHI-D206). A reattachment
      while the presenter's device is live returns
      `invalidArgument` with one API error, one to a device already lost
      `deviceLost`, and neither makes a native call; `releaseParkedPresenters`
      of a live device returns `none`; and a surface that reports an extent of
      its own of zero by zero, met in a rebuild, gives `invalidArgument`
      (RHW3, RHW7, RHI-D187). So it does in a creation and in a reattachment
      after the drain, as does a size of zero passed for a surface that states
      none: no swapchain is asked for, the new surface is released once, the
      callback names the extent and there is no API error; the window then
      takes a presenter, and the detached one reattaches, once its size has an
      area. With a usable extent of the surface's own, a size of zero, or one
      beyond what the surface takes, passed to a creation or to such a
      reattachment is not refused, and
      after the zero an acquire passed zero again is `paused`. Where the
      surface's own extent changes between two acquires that pass the same
      size, the second grants a lease of a new generation at the new extent,
      though the old swapchain would answer suboptimal; where the size passed
      changes and the surface's own extent does not, it grants one of the same
      generation, the surface and the swapchain staying as they were and no
      other of either asked for (RHW2, RHW3,
      RHI-D193, RHI-D198,
      RHI-D205). On a swapchain that fits, that read of the extent fails for
      memory, with a lost surface and with `VK_ERROR_UNKNOWN`, in turn: the
      acquire returns `outOfMemory`, nothing retired, surface lost, every
      generation retired, and `deviceLost`, the callback told each time, and
      requests no image. One that
      succeeds while another thread marks a loss is followed by the native
      acquire: an image it gives is not leased, the acquire returns
      `deviceLost`, and, with no lease held and every other acquisition
      covered, the drain submits one batch (RHW1, RHW2, RHW7,
      RHI-D211). Of a swapchain retired by a rebuild, two images were
      acquired, of index 2 and then 0, and presented, the program has observed
      both submissions complete, and both fences are unobserved: the first
      one's wait,
      or its status, answered with a memory
      failure and the second's with `VK_ERROR_UNKNOWN`, the next acquire
      returns `outOfMemory` without looking at the second, the device live;
      with the first answered as signalled, it returns `deviceLost` (RHW9,
      RHI-D211). One lease kept across a rebuild is then presented, the new
      swapchain's first lease still held, and neither its frame's point, nor a
      later one that covers it, nor its fence
      is observed; the answers that follow are armed once the present has
      returned. With the look at the point answered with a memory failure
      and the one at the fence with `VK_ERROR_UNKNOWN`, the next acquire
      returns `outOfMemory` without looking at the fence, the device live;
      with the point withheld instead, and every later one that covers it, an
      acquire with a timeout of zero returns `deviceLost`, though the new
      swapchain has an image ready. Both runs end the same where no rebuild
      was made and the frame was presented to the swapchain that still grants;
      with its point and its fence both withheld there, and an image ready,
      the acquire looks at both, asks for no wait of more than zero for either
      and grants a lease (RHW5, RHW9, RHI-D213).
      Where a frame of that swapchain has its fence withheld, and the image of
      a lease acquired after it and discarded, its consuming submission's
      point reached, has its return answered with a lost surface, which the
      callback is told, one acquire looks at the fence before that return and
      again after it, in its
      release phase, and returns surface lost (RHW2, RHI-D219).
      On a presenter with no older work, a memory failure armed before a
      present, once and for the first look at its frame's point, is not met by
      that present: it is enqueued with no report of that failure, the next
      acquire returns
      `outOfMemory`, the callback told, and the one after it, both proofs
      there and an image ready, grants a lease. A discard whose consuming
      submission is accepted, the first look at its point armed with
      `VK_ERROR_UNKNOWN`, returns `none`, and an acquire for a size without
      area made next is `paused`, the device live and the look still due
      (RHW2, RHW9, RHI-D216). In the model, on a presenter made to start with
      exactly two sets of semaphores and fence (RHQ9) and one swapchain that
      always has an
      image ready, each lease is presented before the next acquire and every
      fence is withheld: the third acquire makes a third set and grants a
      lease, and with the library's allocations, but for the debug mode's,
      failing from then on, the lease is presented and, the fences let
      through, the presenter destroyed.
      With that set's reservation refused, and in another run a native
      creation of it for memory, which the callback is told, the third acquire
      returns `outOfMemory` and
      requests no image, what it had made is released once, and the next,
      refused nothing, makes the set and grants a lease of the same swapchain.
      With `VK_ERROR_UNKNOWN` from the creation of the set's second object it
      returns `deviceLost`, the callback told, the first object destroyed once
      inside the acquire, with no image requested and no batch owed to the
      drain for it. The result and the releases are the same, and the callback
      is told, where that second creation is held while another thread marks
      the loss and quarantines the device, and then fails for memory; no older
      object is destroyed then or
      later (RHQ8, RHQ15, RHI-D221). In a run of its own, the third set made
      and its lease presented, the proofs of one frame are let through: the
      next acquire makes no set and reuses that frame's (RHG8, RHW2, RHW5,
      RHW9, RHI-D217).
      Of a retired swapchain that a creation has named, the last frame is
      observed complete and its fence withheld, the request of the acquire
      that made the new swapchain having timed out without an image. With an
      image of the new one ready, an acquire of 50 ms looks at the fence, asks
      for no wait of more than zero for it and grants a lease; a loss
      marked 10 ms after
      its entry ends that lease, and the drain submits one batch, for it. With
      the fence never let through, each of several frames in a row, an image
      ready for each, is granted at once, its acquire looking at every proof
      then due, the fence among
      them, and its record showing no wait of more than zero for the fence or
      for a frame's point, and the old swapchain stays. In the twin the
      creation that named the old swapchain failed for memory, so none can
      grant: the acquire of 50 ms waits for the fence, in requests that each
      ask for no more than the earlier ones left of the 50 ms, and returns
      `timeout`, and with the fence let through 10 ms after its entry
      it releases the old swapchain, creates one and, its image ready, grants
      a lease (RHW2, RHW5, RHI-D218). A timeline of the program's signals the
      points of two presented frames and no others, with both fences withheld,
      and both points until the second present has returned.
      The program then observes the second point and destroys the timeline,
      with no presenter call between that present and the destroy, nor any
      other observation that covers either point. The destroy is clean, and no
      look of any later call of the presenter names that timeline: those for
      the two frames name their fences alone. That call is an acquire, and in
      runs of their own a present of a lease acquired before the second
      present, whose frame signals another timeline, a discard of such a
      lease, and the presenter's destruction with no lease held, each fence let through only once that
      call's first look at it has missed it: a destruction waits for the two in turn, so
      holding the first until both were missed would stall it. So it is, with an acquire, in a run on
      a device with two queues or in the model, where the program does not ask
      that timeline but observes the point of a join on another queue and
      another timeline that waited for the second frame's (RHQ2), and destroys
      the frames' timeline once every `submit` that names it, the join's
      included, has returned (RHQ4, RHQ16, RHW9, RHG7, RHI-D223, RHI-D226,
      RHI-D229).
      The borrow's leg runs on Weston, with the event
      loop's read
      of
      the display armed and the completion of an unrelated operation ready.
      The program makes the borrow ready, which may run that operation's
      callback. Another operation's completion is ready by then, and an event
      of a window is pending on the display. With no cleanup outstanding and
      no rebuild, the program acquires with a timeout of zero: the record
      shows no wait of more than zero asked for and no lock waited for.
      Between the entry and the return of that acquire, of one that waits
      several slices and of a present, no callback of the program's runs but
      the diagnostic one, though the last two wait as they must; the other
      operation's, and the event's, run only once the program takes the
      connection back or its loop runs. A failure
      injected into making the borrow ready comes back from that call, and an
      acquire then given the borrow returns `invalidArgument`, for a window
      with no area too, with no native call; one injected into taking the
      connection back after a granted acquire leaves the lease, which is
      presented once a borrow is ready again, and after a present its point
      and outcome, while the borrow it had ended is not ready in any later
      call, nor is a copy of it kept from an earlier loan or one of another
      connection. For the next case, and for each run below that holds three
      leases, the test has the swapchain's creation ask for two images more
      than its mode's minimum (RHQ9), one more than RHW2 does, and the program
      holds three leases
      before it takes the connection back. A present given none submits, its
      consuming submission included, and is not attempted; a second one, and
      then a discard, made once a `waitIdle` that returned `none` has observed
      the first one's consuming submission, leave its image unreturned, and
      the next acquire with a
      ready borrow returns it once and waits for no semaphore twice
      (RHI-D171). In a run of its own in the model, the program holds leases
      A, B and C. A is presented without a borrow and its consuming submission
      observed as above; B is presented with a ready borrow, its native
      present fails to enqueue for memory, its consuming submission is
      accepted, and the return of A's image in that call gives
      `VK_ERROR_UNKNOWN`, once having returned the image and once not. The
      present returns B's point and failed to enqueue, the callback is told,
      the device is lost, and the next acquire returns `deviceLost`; no return
      of A's image is made again, and the drain submits one batch, for C, and
      quarantines nothing (RHW7, RHW9, RHI-D179). In another run of the model,
      on a surface that states no extent of its own, the three leases are held
      again: A is discarded and its consuming submission observed, B is
      discarded and its own refused for memory, and an acquire with a ready
      borrow has B's refused again and would have A's return answered with
      `VK_ERROR_UNKNOWN`. It returns `outOfMemory` and makes no return, the
      device live and C still good, and so does one asked for an extent
      outside the surface's range, which is not `invalidArgument`. The next
      acquire, refused nothing, submits B's, then returns A's image, and is
      `deviceLost`. In the twin that return is answered with a lost surface:
      the first acquire still gives `outOfMemory`, and the next, B's
      submission accepted, surface lost, the callback told and no other image
      returned (RHW9, RHI-D184). A destruction given none
      makes no call into the window system and reports
      parked: on a live device, which it marks lost and does not quarantine,
      and on a lost one, before the drain and after it; on a quarantined one
      it reports retained. On the live device queue zero's lock is held by the
      contended-retry leg's native connection from before the destruction to
      after its return, once with a lease held, once with the rejected
      consuming submission of a discarded lease outstanding and once with that
      of a present given no borrow: the record shows no attempt at a queue's
      lock, no submission, no wait for the GPU and no image returned, and the
      drain later submits
      one batch in each of the first two and none in the third (RHI-D169,
      RHI-D173, RHI-D225). A detached presenter destroyed without one reports
      released,
      and no device is marked lost.
      Afterwards
      `releaseParkedPresenters` returns `invalidArgument` and releases nothing
      without a ready borrow, before the drain, after it and under quarantine,
      as does a reattachment, and releases that state with one after the drain
      (RHW6, RHW7, RHW9, RHI-D162). The two-connection leg runs on Xvfb, two
      X11 connections, A and B, opened on one owner thread, each with a window
      on one device. A third window, of A, destroyed first on the live device,
      which takes no borrow, is torn down as usual and reports released, the
      device not lost. Then the device is lost, both presenters are destroyed
      and report parked, and after the drain the release given no token
      returns `invalidArgument` and releases nothing; the one given B's token
      releases B's state alone, after which B's window takes a new presenter
      on another device and A's still refuses one, with `invalidArgument`
      before any native call and one API error, until the release given A's
      token. In a second run B has no window, and the release given its token
      returns `none`, A's state staying parked (RHW1, RHW6, RHW7, RHI-D175).
      The blocked-acquire leg, with no cleanup
      outstanding and no
      rebuild: a render
      thread submits window 2's off-screen pass, which names no lease, to
      queue zero while window 1's acquire is blocked: the acquire holds no
      lock across any native request for an image, each slice included, which
      the test build's record of the library's locks shows, the `submit` takes
      queue zero's lock before the
      acquire returns, and each wait the acquire requests is at most 250 ms
      and at most what the timeout then leaves. Window 2's present follows the
      acquire on the
      owner thread; its delay is recorded with the run and has no bound, since
      a wait may be rounded up and the thread descheduled (RHG3, RHW6,
      RHI-D109, RHI-D225).
      The contended-retry leg, apart
      from it: an acquire that must resubmit a rejected consuming submission
      while another connection's FIFO present holds queue zero's lock, here
      and below a test's own native connection, with a window and a thread to
      itself, that presents on the same device under the library's own lock,
      returns `timeout` once waiting for the lock has used its budget, with
      no native acquire and the cleanup still outstanding, its elapsed time
      recorded apart from the budget, which bounds only the waits it requests,
      and the next acquire after the lock is free retries it (RHW2, RHI-D76).
      In the model, an older swapchain's lease was discarded and its consuming
      submission rejected, and the program holds two leases of the current
      one, one more than its bound: with that lock held, in the model's time,
      at the acquire's one immediate try and free 5 ms later, an acquire of 50
      ms returns `timeout` after that try, without
      the extent's query, whether or not the surface's own extent has changed;
      with the lock free, it makes that submission, and returns `timeout`
      where the extent has not changed and, its image ready, a lease of a new
      swapchain where it has (RHW2, RHI-D209).
      In the same leg, two fibers on the owner thread call acquire on one
      presenter while that lock is held: the second does not enter the
      call while the first waits, and no binary semaphore is waited for
      twice; a second fiber of the same thread, readied to destroy the
      object on a lost device while the first waits inside a call, does
      not run until that call has left; the call leaves once the lock is free
      or its slice has found the loss, and the destroy then completes (RHG3,
      RHW6, RHQ16, RHI-D90).
      An acquire with the longest timeout (`Duration.max`) behind a lock held
      until its second wait for it has begun waits for it and takes the lock
      once it is free, never
      returning `timeout` at once, and then makes its native acquire (RHW2,
      RHI-D93); the record gives each wait for the lock a deadline 250 ms
      after the clock's reading it was made from, as the first
      has in the next case (RHG3, RHI-D164). So does an acquire with a timeout
      of about 584
      years, whose sum with the clock's reading wraps into the near future,
      behind a lock held past that wrapped deadline, where a check that
      the sum lies before the reading would also time out early. That timeout
      passes the largest native value by about 10 ms, and the lock is held 50
      ms, so what remains fits again: the value recorded for the first native
      acquire's conversion is exactly the recorded remainder in nanoseconds,
      neither saturated nor wrapped, its argument is the slice, and the
      remainder is the timeout less a time between the 50 ms,
      counted from the acquire's entry to the lock's release, and the call's
      whole duration (RHI-D109). Saturation is checked at
      the conversion itself, with no lock: a remainder of `Duration.max`, and
      the least one that passes the cap, each become the cap, and the greatest
      one that fits, and zero, convert exactly; under both caps of the
      acquire, `UINT64_MAX` and one below it where forward progress cannot be
      guaranteed, and under that of the cleanup's wait and of the wait for a
      present fence. A slice's deadline for a lock is checked the same way:
      a slice that ends exactly at tick `long.max - 1`, one that would end a
      tick later and one cut to the 100 ms left before `MonoTime.max` each get
      that tick as their deadline, and the lock's own conversion
      (`Deadline.at`) is asked and does not answer "never" (`isNever`) for
      any; with a reading at either of the two last ticks the lock is tried
      without blocking, and so it is, on either backend, for a timeout of zero
      (RHG3, RHI-D164, RHI-D168). An acquire, a cleanup's wait for the point
      of a discarded lease in a recovery and a recovery's wait for a present
      fence that start with `Duration.max`
      and nothing to wait for before them are each kept waiting for at least
      two slices. Every wait of more than zero records as its remainder
      `Duration.max` or what was left of it at that moment, never an earlier
      slice, as the
      converted value the cap of its own native call, and as the argument the
      slice's 250 ms, and was made with no lock held (RHG3, RHW2, RHW6); an
      immediate look records zero for all three. The caps are, for the
      acquire, `UINT64_MAX`,
      or one below it while an image of a retired generation is held, and for
      the other two `UINT64_MAX`, the largest value `vkWaitSemaphores` and
      `vkWaitForFences` take, which no
      surface changes. Each is observed through what the test build records
      for every native wait, since a call that returns at once cannot reveal
      it (RHW2, RHQ9, RHI-D99). In four runs an acquire with `Duration.max`
      waits for an image, for a consuming submission's point in a recovery,
      for the recovery's present fence and for queue zero's lock, which stays
      missing
      or held: another thread marks a loss after the first slice, and
      quarantines the device too in a second variant of each, and the acquire
      returns `deviceLost` once the slice then in progress, or the next one
      where the mark falls between two, has ended, with no request after the
      reading that found the loss, and with the lock still held in the run
      that waits for it. A native acquire paused after it took an image, while
      another thread marks the loss, grants no lease: the acquire returns
      `deviceLost`, and the image is released with the presenter's native
      state after the drain. The drain's leg runs in the model, over a
      stand-in for the window system that withholds the signal of an
      acquisition's semaphore after it has given the image. That acquisition
      is once the one just described, once a lease's whose device is lost
      before its first submission, once one whose submission returned
      `deviceLost` before its native call, once one whose present fence's
      reset had an unmapped result, and once one whose consuming
      submission was rejected, of a retired generation; each with the
      presenter attached, and destroyed first, so that it is parked. The
      queues are idle otherwise. `waitIdle` submits one batch for it, and
      until the signal comes it does not return and nothing native is
      released; then it returns `deviceLost`, the drain is established, and
      the reattachment, the destruction or `releaseParkedPresenters` releases
      the state exactly once. Quarantined instead, the device gets no batch
      and the state is never released. A batch refused for memory gives
      `outOfMemory` and no drain, and the next `waitIdle` submits it once;
      with two such acquisitions and the second's refused, the first batch is
      not repeated; nor is either once the native wait failed after both were
      accepted, or in a `waitIdle` made after the drain. A batch answered with
      a loss is followed by the other acquisition's batch and then by the
      native wait, which gives the drain; one answered with `VK_ERROR_UNKNOWN`
      gives `driverError`, a quarantined device, no native wait and no
      release, and the next `waitIdle` gives `deviceLost` with no drain. A
      frame's submission answered with `VK_ERROR_UNKNOWN` before, and in
      another run a discard's, which returns `deviceLost`, each once with the
      wait enqueued and once not,
      which the library is not told, gets no second wait: a native wait that
      succeeds and one that reports a loss both give `driverError`, a
      quarantined device and no release, with the presenter attached and
      parked, and also where a native loss had been reported before. A frame's
      submission that itself reports a loss gets no batch, and a native wait
      gives the drain; so does an accepted frame whose render-finished
      consumer alone had the unmapped result, and a frame that had it after
      its point was observed. A `waitIdle` of a live device,
      with a lease held, that finds a counter below the last accepted value,
      one above every value handed to the driver, a counter read that reports
      a loss, or whose native wait itself reports one, submits the batch and
      waits again before it establishes the drain, also when the batch itself
      reports a loss; in each, that batch refused
      for memory gives `outOfMemory`, answered with `VK_ERROR_UNKNOWN`
      `driverError` and quarantine, and the second wait failing for memory or
      with an unmapped result `outOfMemory` or `driverError`, never
      `deviceLost`, no drain in any, and the call after a failed wait makes no
      batch again. With no acquisition uncovered, each makes one native wait
      and no batch and gives the drain. An acquisition a submission accepted
      has waited for gets no batch, its present enqueued, failed to enqueue or
      not attempted (RHQ4, RHQ5, RHQ6, RHQ9, RHW5, RHW7, RHW9, RHB17, RHB18,
      RHI-D170, RHI-D173, RHI-D174). An acquire
      with `Duration.max` whose image comes
      only in its fourth slice grants the lease (RHW2, RHW7, RHQ5, RHI-D159).
      A loss marked just before a present last reads the mark leaves the
      native present unmade and the presentation device lost; one marked while
      the native present is paused leaves the presentation what that call
      returns; the point is returned both times, and the native state waits
      for the drain (RHW9, RHI-D161). In the mock with a reserved queue, a
      simulated holder keeps that queue's lock, as a FIFO present does, while
      the presenter's submission to queue zero is accepted and its present
      waits for the lock. Another thread marks a loss, and in a second run
      quarantines the device too: the present returns within one slice, while
      the lock is still held, with the point and device lost, and no native
      present, fence armed or consuming submission follows; the holder's own
      present then returns what it would have (RHW9, RHI-D163). An independent
      `submit` to queue zero from another thread is accepted while the present
      waits. A native present paused, by RHQ9, after a clean deciding reading
      and before the library sees its result, and which then fails for memory,
      a loss having been marked meanwhile, reports that it failed to enqueue
      and is followed by no consuming submission.
      The timing leg:
      window 1's FIFO present
      blocks while the render thread submits, each run making one `submit`
      per frame and waiting for that submission's point before the next,
      100 calls blocked and 100 not, the fixture confirming the block by the
      present lasting
      longer than a refresh interval; before the leg, a calibration makes two
      runs of 100 calls each, made as the leg's with nothing blocked, and
      passes when the larger of their 95th percentiles is within twice the
      smaller; it is made up to three times, each attempt with two runs of
      its own, stopping at the first that passes, and the leg's 100
      unblocked calls are made after it, never taken from it. Every 95th
      percentile is the nearest-rank one. The leg records the native
      present's entry and exit, each `submit`'s entry, each wait for a
      lock and the moment each lock is taken; it starts the submits near the present's entry and counts
      a `submit` as overlapped only when the presenter took its lock, the
      mock's wrong lock counting as its lock, before that `submit`'s entry,
      and the present then lasted more than twice the unblocked run's 95th
      percentile of a call after that entry; the blocked run, or the
      wrong-lock mock's, with fewer than 95 of its 100 calls overlapped is
      inconclusive, not passed. The leg runs beside that wrong-lock mock,
      which must fail, and an isolated control with no present, which must
      pass and to which the overlap count does not apply, since none of its
      calls can overlap a present (RHI-D76). Where a
      present queue is reserved, the leg passes when a calibration passes
      and the blocked run's 95th percentile is within twice the leg's
      unblocked run's, and is inconclusive, not passed, when all three calibrations fail;
      a leg that fails is made again, with a fresh calibration and fresh
      runs, up to three times in all, and fails only when all three fail;
      a reserved queue runs in a mock where no device has one, its native case
      recorded as unavailable; where none is reserved, the calibration is
      still made and no verdict given, so a blocked run in which 95 overlapped
      calls cannot be induced is recorded as inconclusive, with its count,
      which completes the leg (RHI-D111): the ratio of the leg's two 95th
      percentiles is recorded with
      the run, as are the calibration's attempt count and ratios, and the stall the blocked present causes
      window 2's events on the owner thread. Every run records its raw
      ratios, its outliers and its longest stall beside the verdict;
      destroying window 1
      while the library's allocations fail leaves no step outstanding and
      window 2 alive, the reservation made at creation, while a driver
      memory failure injected at its consuming submission three times is
      retried and succeeds, and injected four times marks the device lost and
      quarantined; window 1 is destroyed on a live device, with the library's
      allocations failing, while the program holds the most leases it can of
      the current swapchain and one of each of two retired ones: each is
      consumed once and its image returned once, no native present is made,
      the presenter reports released, and its twin, with every lease discarded
      before the destroy, makes the same consuming submissions and image
      returns, which each discard's own cleanup may group and query
      differently (RHW9); before each of the two, a pass that attaches a
      lease's view and a view of the program's is recorded, with a copy from
      another texture of the program's, one with no live view, and ended and
      its pool kept: neither the discard nor the destruction waits for the
      recording,
      each is clean, and resetting the pool afterwards is clean; the same with
      the command buffer still open, its pass closed, when the lease ends:
      ending it then succeeds, clean, with no native call on it; where a
      command after the pass has exhausted the pool's reservation before the
      lease ends on a live device, ending it returns `outOfMemory` (RHC11),
      and where a loss is injected and observed while it is open,
      `deviceLost`, each clean and with no native recording call; a command
      recorded into it after the lease's end that names nothing of the lease
      is clean and reaches no native call, and so is a draw recorded into a
      pass that was still open when the lease ended, its PSO bound in that
      pass before, and ending the recording then succeeds, whether or not the
      program ends the pass first; a texture with no live view that only a
      copy recorded after the lease's end names is destroyed before the pool's
      reset, clean; where another thread has observed an injected loss before
      the program's present of a recording whose lease it still holds begins,
      the present returns `deviceLost` with no API error and no native call
      (RHW2, RHI-D151); on a live device, after the pool's
      reset, which returns its reservation, a new recording from it is
      submitted and runs; in a fresh recording that
      never named the lease, a pass of nine colour views, the last of them the ended
      lease's, gives one ended-lease error and no other, with command space left and
      without, and a pass of the program's own after it is dropped, `end` and
      `submit` returning `invalidArgument`, while the same after a command that
      found no space gives the one error and `outOfMemory` (RHW2, RHI-D252);
      submitting the buffer that recorded the lease instead gives one
      ended-lease error, and nothing reaches the driver, whatever the call
      returns, also when a later lease of a live presenter has the same image;
      presenting the ended lease, discarding it again, or giving a live one to
      another presenter returns `invalidArgument` with one API error each and
      no native call, as does a lease of the device lost before, given to its
      presenter after a reattachment, and so without the debug mode, which
      alone reports it
      (RHW2, RHI-D187); a further render view of a lease's texture is null, and
      a recording that holds a live lease, given to a plain `submit` or to the
      present of another lease, is one API error, captured (RHW2, RHI-D257);
      all of it over a stand-in from the
      acquisition on (RHQ9), and destroying, before the pool is
      reset, the program's view alone, or in another run the texture the copy
      reads, is one API error, the recording's hold on it (RHV4, RHG7,
      RHI-D130, RHI-D145); for a
      new extent passed by the program, on a surface that states none of its
      own (RHW3) and does not change, while an older lease is held, a rebuild
      whose first reservation fails returns `outOfMemory` with no native
      creation, and the old lease can be presented, and then the old
      swapchain, asked at its own extent again with the failure still armed
      for a rebuild's first reservation alone, grants another of the same
      generation, the surface and the swapchain staying as they were and no
      other of either asked for, while
      an out-of-date one, asked at its own extent, has its rebuild tried
      again, which returns `outOfMemory` while the failure is armed (RHW2,
      RHW5, RHI-D199); with every
      earlier frame of the old swapchain observed complete and its present
      fence seen signalled, so that only the held lease is left, the new
      swapchain's enumeration giving one image more than was asked for, by
      injection, and the second reservation failing, or in another run the
      enumeration itself for memory, it returns `outOfMemory`,
      the new
      swapchain is destroyed without an acquire or a consuming submission, and
      the old lease can still be presented or discarded; while it is held,
      each further acquire returns `timeout` and creates nothing, and in
      another run, with a second lease of that swapchain then discarded, after
      the rebuild that failed, and its consuming submission rejected, one
      refused for memory again returns `outOfMemory`; after it is
      presented, and the present enqueued, an acquire of 50 ms returns
      `timeout`, with no creation either, while the present fence's status is
      withheld though the submission is observed, and in another run while the
      fence is seen signalled and the submission's point is withheld, as is
      every later one that covers it, each recorded wait asking for no more
      than the earlier ones left of the 50 ms; once both are there, the
      acquire destroys the old swapchain, then creates one
      that names none, and grants a lease; when the lease is discarded
      instead, the acquire waits for the consuming submission's point and for
      no fence on that lease's account, returns the image and goes on in the
      same order; the same four steps follow a native
      creation that fails for memory after it named the old swapchain, and a
      creation that fails for memory in the last of them returns `outOfMemory`
      and is repeated by the next acquire, still naming none (RHQ9, RHW5,
      RHI-D139); the same second
      failure in a presenter's creation leaves
      nothing behind, and in a reattachment leaves the presenter detached
      (RHW7, RHW9, RHI-D117, RHI-D131);
      a stand-in surface that lists the four formats of RHW1 in the reverse
      order, after `rgba16Float` and after `bgra8Unorm` in another colour
      space, gives leases of `bgra8Unorm`, and with the first of the four
      withdrawn one by one before a creation, `rgba8Unorm`, `bgra8Srgb` and
      `rgba8Srgb`; a rebuild keeps `rgba8Unorm` when `bgra8Unorm` comes back,
      and takes `bgra8Unorm` when `rgba8Unorm` is gone; after a lease of
      `rgba8Unorm`, a generation of `bgra8Unorm` whose surface is lost before
      it grants one is followed, on a surface that offers both, by
      `rgba8Unorm`, and a reattachment there gives `bgra8Unorm` (RHW5,
      RHI-D194); a creation, a rebuild
      and a reattachment ask for the present mode's minimum and one more, and
      for the maximum where that equals the minimum (RHW1, RHW2, RHI-D191);
      the swapchain is created with a present-mode list naming only that mode,
      every creation
      structure captured, a rebuild's and a reattachment's included, has
      `clipped` off with copies allowed and without, and transfer-source usage
      only with them (RHW2, RHI-D156), and the bound
      uses the image count read from the swapchain; over the stand-in, lease A
      is held while acquiring B reports out of date by injection: the next
      acquire, made
      with `Duration.max`, records the lower cap as its converted value and
      grants a lease of a new
      generation, its bound not counting A, and A, its handles still usable,
      is then presented: enqueued, suboptimal and out of date each leave the
      new generation in place, and a lost surface, injected as the answer
      while the new lease is held, retires it too, so that the new lease can
      only be discarded, and the acquire, repeated until it grants, returns
      surface lost with no native acquire until both leases have ended and
      RHW5's proofs have arrived, and then grants a lease on a new surface,
      after the swapchains and the old surface are destroyed (RHW5, RHI-D136);
      with that new surface listing FIFO alone for a presenter created with
      mailbox, in another run without transfer-source usage for one created to
      allow copies, in a third with no format of RHW1's list, and in a fourth
      with no support for queue zero, the acquire
      returns `unsupported`, the callback
      told which, with no query given the mode, no swapchain and no image
      requested, the surface is released and the device live; the next
      acquire, the capability still missing, does the same with another
      surface, and one made once it is back grants a lease (RHW2, RHW5,
      RHI-D186); the same four on the surface the presenter has, at a rebuild
      for a new extent, leave it and the old swapchain in place and a held
      lease good to present; with the swapchain's creation on that new surface
      answered
      with `VK_ERROR_NATIVE_WINDOW_IN_USE_KHR` the acquire returns surface
      lost, releases that surface, leaves the device live and is repeated
      until the window is free; the same answer to a rebuild for a new extent,
      while an older lease is held, returns surface lost, that lease can then
      only be discarded, and the acquires after it go on as after a lost
      surface (RHW5, RHI-D185); a memory failure of a rebuild's first query
      leaves the old swapchain granting leases of its generation at its own
      extent;
      the twins present A with a
      submission that is rejected once and then retried, and discard A; in
      each, A's swapchain is destroyed only after A has ended and RHW5's
      proofs have arrived; with the surface lost by injection while A is held,
      presenting A is refused with `invalidArgument` and nothing is submitted,
      each acquire returns surface lost and makes no native acquire, and after
      A is discarded, an acquire that observes A's consuming point releases
      the swapchains, then the surface, and grants a lease on a new surface,
      while one whose budget ends before that point still returns surface lost
      (RHW5, RHI-D114); in a run of its own, a second lease of that surface is
      held throughout, A's consuming submission is rejected once for memory,
      and the next acquire's budget ends while another connection's FIFO
      present holds queue zero's lock, as in the contended-retry leg: it
      returns surface lost, not `timeout`, and makes no native acquire, and
      once the lock is free the next acquire submits that consuming
      submission, which is accepted once and never repeated, and returns
      surface lost again; in its twin that next acquire takes the lock at
      once, the submission is refused for memory again, and it returns surface
      lost, not `outOfMemory` (RHW2, RHW9, RHI-D160, RHI-D181); on a presenter
      created to
      allow copies, each lease
      granted is cleared through its view in a pass, the recording ended, and
      the lease discarded, until a grant brings back an image already seen,
      under a new serial: of N images the swapchain holds, N + 1 grants do, an
      acquire that times out being repeated and the count starting over when
      the generation changes, and the model, which has no window system,
      forces the identity. That lease is cleared, copied to memory after a
      barrier from the pass's write to the copy's read, followed by a barrier
      to the host, and presented: clean, though the program records no
      `initializeTexture` and waits for no earlier frame, the pixels read
      being the clear's, which an unclipped swapchain makes certain
      (RHI-D156), and clean again when
      every earlier lease was presented instead. In a run of its own, after
      either history, the lease is copied to memory with no pass before or
      after the copy, a barrier to the host following it, and presented: clean
      too, whatever the copy reads, since nobody states the contents. The
      passes of a discarded recording never ran, so an image may still be in
      its first native layout, which the presenter's transition starts from
      (RHW2). Without the barrier between pass and copy in the first sequence,
      one hazard
      between them, captured over a stand-in
      from the acquisition on (RHQ9, RHW2, RHM8, RHI-D137, RHI-D148); a
      presenter is created on a device with only the predecessor `EXT`
      swapchain and
      surface maintenance extensions, the pinned Mesa with its `KHR` pair
      hidden from enumeration and from enabling, the test confirming that the
      `EXT` entry points are called, and on one with both pairs, as that Mesa
      exposes, using one of them (RHI-D111); and it is
      refused with `unsupported` with neither and with a mixed pair, the
      `KHR` swapchain extension with only the `EXT` surface one; a loss invalidates
      both presenters' leases, neither reattaches before the drain, and a
      presenter destroyed before the drain reports that it parked its native state, which stays parked until
      `releaseParkedPresenters` releases it, and that call made while
      another call on the device, a recording call included, is in progress
      is reported by the debug mode, a command buffer merely left open not
      counting (RHG3, RHW1, RHW2, RHW6, RHW7, RHW8, RHW9, RHI-D37,
      RHI-D39, RHI-D40, RHI-D41, RHI-D43, RHI-D45, RHI-D46, RHI-D48,
      RHI-D49, RHI-D52, RHI-D54, RHI-D55, RHI-D61, RHI-D66, RHI-D76, RHI-D114,
      RHI-D117, RHI-D130, RHI-D131, RHI-D136, RHI-D137, RHI-D138, RHI-D139,
      RHI-D145, RHI-D147, RHI-D148, RHI-D150, RHI-D151, RHI-D156, RHI-D159,
      RHI-D160, RHI-D161, RHI-D162, RHI-D163, RHI-D164, RHI-D168, RHI-D169,
      RHI-D170, RHI-D171, RHI-D173, RHI-D174, RHI-D175, RHI-D176, RHI-D179,
      RHI-D180, RHI-D181, RHI-D182, RHI-D184, RHI-D185, RHI-D186, RHI-D187,
      RHI-D191, RHI-D192, RHI-D193, RHI-D194, RHI-D198, RHI-D199, RHI-D200,
      RHI-D201, RHI-D204, RHI-D205, RHI-D206, RHI-D207, RHI-D209, RHI-D210,
      RHI-D211, RHI-D213, RHI-D214, RHI-D216, RHI-D217, RHI-D218, RHI-D219,
      RHI-D221, RHI-D222, RHI-D223, RHI-D225, RHI-D226, RHI-D229, RHI-D233).
24. **Concurrent descriptor copies** (in part). Several threads copy from
    one source range into disjoint destinations, then the source and one
    copy are replaced while another copy is read, on the emulated path and
    under a host race detector: exactly the surviving views remain, and the
    remaining copy samples correctly (RHD5, RHB9).
25. **Tracker probes.** CPU-only event traces against the tracker, as an
    independent review of the prototypes ran them on 2026-12-19 against P3's
    `Tracker`: a write and an unwaited read stay a hazard when an unrelated
    queue waits for the writer; a first read of a texture never initialized
    is reported; textures at one offset of two heaps do not collide; a
    fragment read after a barrier to the vertex stage is a hazard. P3's
    `Tracker` gets all four wrong; the library's tracker must get them right,
    and agree with an independent graph model on random traces (RHV3): the
    model keeps every access, lists each conflicting pair nothing orders,
    drops those whose earlier access is subsumed and compares the rest
    exactly; it also checks, without dropping any, that each later access with
    an unordered conflict over some byte has a report over that byte. One
    trace by hand: on queue 0, A writes X and B, after a barrier from A's
    write to its own, overwrites all of it; C on queue 1, which waits for
    nothing, reads X: one hazard, B with C, and none required for A; with B
    writing half of X, A with C is reported too, and with B not ordered after
    A, all three pairs are. With B rejected after its replay, or declared
    conservatively, A with C is reported as a hazard (RHV3, RHI-D135); and
    with B held after its replay and before its outcome, C submitted meanwhile
    from another thread and B then rejected, A with C is the one hazard
    reported, while with B accepted instead it is B with C; the tracker is
    told B's outcome directly, since a captured `submit` reports acceptance
    (RHQ9, RHV3, RHI-D142). A
    compute write, a barrier to the vertex stage and a draw whose PSO has a
    vertex and a fragment shader, with the read declared for the vertex
    stage alone and then for the fragment stage alone: clean, then one
    hazard; the vertex read declared conservatively over both stages gives
    exactly one possible hazard (RHV2, RHV8, RHI-D35). A write of X in the
    compute stage, a barrier to `compute`, then a barrier from `compute`
    and `vertex` to the reader: ordered, since the scopes intersect; its
    twin, whose second barrier's source stages share no stage with the
    first's widened destination, is reported (RHS1, RHI-D56). So is a write, a
    barrier to `indexInput` and then one from `mesh` to the reader, which with
    `vertex` for `mesh` is ordered (RHI-D258). On one
    queue, a write in one submission and a read in the next ordered by a
    barrier at the start of the second: clean; the same across two queues:
    a hazard (RHS5, RHI-D68). A transfer writes a texture, a barrier makes it
    visible to `colorRead` alone in `colorOutput`, and a pass without a draw
    loads and stores it: one hazard, the transfer's write with the store; with
    `colorWrite` named too, clean; and a pass that clears and stores it is clean
    after a barrier to `colorWrite` alone. The load, the clear and the store of
    one pass are never a pair, in one segment and in two in different command
    buffers, but two draws of it that write one storage texture are. A copy from
    the texture after the pass is clean after a barrier from `colorOutput` and
    `colorWrite` to `transfer` and `transferRead`, and a hazard without it
    (RHS2, RHI-D254). Two passes that clear and store depth planes 0 and 1 of
    one 3D mip level, and two copies into regions of those planes, are each
    reported as a hazard, and clean with a barrier between; planes of two mip
    levels, and two array layers, are clean without (RHI-D253). A dispatch
    writes the declared range of a root, and a second one with that root, no
    barrier between, is a hazard with one workgroup and clean with (0, 1, 1),
    which adds no coverage either; an indirect dispatch whose record holds (0,
    1, 1) is the hazard again (RHG1, RHV2, RHI-D259). A dispatch writes X, a
    barrier from
    `compute` and `shaderWrite` to `transfer` with no destination access, a
    barrier from `transfer` with no source access to `compute` and
    `shaderRead`, and a dispatch reads X, with no transfer command between:
    ordered by RHS1, and on Metal only if the backend closes the chain
    (RHB12); its control merges the two into one barrier from `compute`
    and `shaderWrite` to `compute` and `shaderRead`, and both run on every backend, the
    chain also split across two submissions to one queue (RHI-D69), where
    the second barrier, which names no source access, is the first of its
    command buffer and carries full device visibility (RHB12). Over two
    command buffers: in the first, a dispatch writes X and a barrier goes
    from `compute` and `shaderWrite` to `transfer` with no destination
    access; in the second, a barrier from `vertex` to `fragment` with no
    access kinds, a barrier from `transfer` with no source access to
    `compute` and `shaderRead`, and a dispatch reading X: ordered by RHS1
    through the first and third barriers, and on Metal only if the second
    command buffer's first barrier takes every stage on both sides, with
    full device visibility, which orders the pair by itself, the third
    absorbing nothing from it; its control exchanges the
    last two barriers. Both run on every backend, in one submission and
    split over two at the command buffers' boundary (RHB12, RHI-D77,
    RHI-D84). In one command buffer, a first barrier, a render pass that
    draws, a dispatch writing X, a barrier from `compute` and
    `shaderWrite` to `compute` and `shaderRead`, and a dispatch reading
    X: the Metal backend emits the second barrier with `compute` alone as
    its source stages, so it does not wait for the pass's fragment work;
    with a barrier from `fragment` to `compute` between the pass and the
    first dispatch, the last barrier, chaining with it, takes `fragment`
    too; every pair RHS1 orders stays ordered (RHB12, RHI-D84). In one
    command buffer, a dispatch writes X, a first barrier goes from
    `compute` and `shaderWrite` to `transfer` with no destination access, a
    later barrier from `transfer` with no source access to `host` and
    `hostRead`, and the host reads X after observing the submission's
    point: ordered and visible to the host by RHS1, and on Metal through
    the first barrier, whose destination includes `host` with host
    visibility whether or not it names it; the source the backend computes for
    the later barrier, after widening and after mapping, is the native stages
    that stand for `transfer` (RHB19) and no other, read before a native call
    is made or left out, since RHB12 lets the host's part need none, and a
    call that is made carries that mask; the same program with a copy writing
    Y, in other memory, between the two barriers, `transferWrite` as the later
    barrier's source access, `compute` and `shaderRead` beside its host
    destination, and a dispatch after it that reads X and Y: both reads are
    ordered and give what was written, and the later barrier's source is
    checked in the same way, the native mask where a call is made; a mutant
    backend whose
    first barrier leaves `host` out loses the host's visibility of X, so the
    check can fail (RHB12, RHS3, RHI-D84, RHI-D152, RHI-D157). On a
    device that does not offer `mesh`: a compute write W, a barrier from
    `compute` and `shaderWrite` to `mesh` and `transfer` with no
    destination access, a barrier from `mesh` and `compute` with no source
    access to `compute` and `shaderRead`, and a compute read R: a hazard,
    in the tracker and through the backend's lowering alike, since the
    effective stages share none; with `transfer` added to the second
    barrier's source stages: ordered. The negative is never submitted
    (commands section 3, RHB8, RHI-D74). On a compute-only queue: a compute
    write, a barrier from `compute` and `shaderWrite` to `fragment` and
    `transfer` with no destination access, a barrier from `fragment` with no
    source access to `compute` and `shaderRead`, and a compute read: a hazard,
    never submitted, since the queue offers no `fragment`; with `transfer`
    added to
    the second barrier's source stages: ordered. On a copy-only queue, a
    copy writes X, a barrier goes from `transfer` and `transferWrite` to
    `fragment` and `transfer` and `transferRead`, and a copy reads X:
    ordered, through `transfer` alone; with `fragment` alone and no
    destination access as the destination: a hazard, never submitted. A barrier from
    `compute` and `shaderWrite` to `fragment` and `shaderRead` on a
    compute-only queue, and to `fragment` and `transfer` with `shaderRead`
    and `transferRead`, leave no destination stage and, respectively, only
    `transfer` with `transferRead`: the dropped access kind is not emitted, and the
    recorded native barriers are clean under validation, never submitted
    (commands section 3, RHC10, RHV3, RHI-D78).
26. **Wire-schema goldens** (in part). One root and its nested structs in D,
    Slang and Metal, with arrays, matrices and triples: generated offsets
    and the shaders' reflection match golden bytes, and readback of a
    GPU-generated root matches the CPU's packing. Roots at a heap's base
    plus 4 and null after a valid root are checked against a CPU oracle
    before any GPU run. A struct behind a pointer with padding it does not
    declare, a pointer to an array, and two structs of one name from two modules,
    each met directly and through a second pointer, fail to compile, while a
    struct that holds a pointer to itself and one named twice compile, for every
    path, and a shader that follows the pointer to itself reads the value behind
    it; two
    elements of a struct that holds three floats and nothing else, read through
    a pointer, lie 12 bytes apart on both APIs (RHI-D238). The compiled address arithmetic of each module, read
    from its disassembly, is checked against a CPU model at the indices
    `0x7fffffff`, `0x80000000` and `0xffffffff`, without dereferencing an
    invalid address: a portable module must compute the first exactly, and
    only a `largeIndices` module may use the others. A native run past 2^31
    runs only where the heap is that large, and requires the pointer plus
    the offset plus the access width to fit (RHP3, RHP11).
27. **Timeline order** (in part). A queue gated by a controllable event
    signals value 1 while another queue tries to signal 2 on the same
    timeline: the debug mode reports it at the second submission. Values that
    do not increase, values one past `maxTimelineStep` from the current
    value, from a value still pending or from one that an unfinished
    submission waits for, a wait for a reached point one past
    `maxTimelineStep` behind the current value,
    and waits for a value above the greatest that an accepted submission
    signals and that the counter has reached are each reported, and refused
    with `invalidArgument` without the debug
    mode too; values
    exactly `maxTimelineStep` away and a wait for the initial value, each with
    no older submission that waits for the timeline unfinished or not yet
    observed complete, and every other
    distance legal, are not (RHQ3, RHV4). The distances are checked with
    `maxTimelineStep` lowered to
    2^31 − 1, since the owned drivers report `UINT64_MAX` and no value of RHQ3
    lies that far away; that the record reports the driver's true limit is
    checked apart, and no submission the debug mode reports is sent to the
    driver (RHI-D111). With M for 2^63 − 1, a timeline created at M − 1 takes
    a signal of M; one created at M, or that has reached it, has a signal of M +
    1 refused with `invalidArgument`, as one error, on its own queue and with
    nothing else wrong; and a timeline at M is created, and one at M + 1 is
    null with `invalidArgument` told to the callback and no error of RHV4
    (RHI-D264). On a clock the test controls, a wait for a value nobody has
    signalled returns `timeout` at once for a timeout of −1 tick, of the least
    one and of zero, and after all of it for one a tick short of
    `Duration.max`, no native argument longer than a piece and none wrapped;
    with `Duration.max` it goes on until a submission signals the value, or
    returns `deviceLost` at an injected loss, and a wait for M + 1 only the
    last (RHQ4, RHQ5). _Values nobody signals:_ on a timeline made at 0, a
    submission that signals 2 is accepted and held back, and submissions that
    wait for 1 and for 2 are accepted, while one that waits for 3 is refused
    and is one error. A host wait for 1 returns `none` once the counter is at 2.
    On another queue, a reader of what the held submission writes is clean
    after a wait for 2 and a hazard after a wait for 1, which covers nothing,
    each in a run of its own and with no earlier wait on the reader's queue,
    the hazard captured (RHQ3, RHS5, RHI-D268). In this case and in those that
    follow, a
    submission's completion is on a timeline of its own, unless the case has
    it signal the one under test. With L
    for that lowered step, each in a run of its own: at the current value L +
    1 a wait for 0 is refused and reported, and one
    for 1 accepted; at 2, a wait for 1 is refused and reported, as one error,
    while an accepted signal of L + 2 is held back, and a signal of L + 2, as
    one, while a submission on another queue that waits for 1, its wait
    satisfied before it was made, is unfinished; the same signal with that
    submission complete and not observed is accepted or refused, with no
    error, and with it observed complete is accepted (RHI-D271); at 2, with a
    submission that
    waited for 1
    complete but not
    observed, and one that waits for 2 held back, a signal of 1 + 2^30 − 1,
    half the step past 1 rounded down, is accepted, and one of L + 2 accepted
    or refused with `invalidArgument`, and not reported; refused, it is
    accepted once both have been observed complete. Each is accepted or
    refused alike with the debug mode and without (RHQ3, RHV1, RHI-D202). A
    retiring allocator's returned point is checked at the submission that
    waits for it, against new signals too: with the timeline's current value 2
    and the last retirement at 1, a submission signalling L + 2 while waiting
    for the returned 1 is refused and is two errors, one for each of its
    points, one signalling L + 1 and waiting for 1 is
    not, and one signalling L + 2 and waiting for a later point 2, which
    the program substituted, is not (RAL10, RHQ3). The
    two-queue cases run natively on a device with two queues (RADV) and
    through the model where a driver has one (lavapipe).
28. **Ownership models** (planned). The interval-set models of oracle 5 run
    over compositions whose parents overlap, which must refuse to be built,
    and over double frees before and after the units are reused: the first
    refused, the second outside the contract (RAL17). It includes the two
    witnesses an independent review ran against P7 on 2026-12-19, in debug
    and optimized builds: a retirement repeated after the first reached the
    parent and before reuse must be refused with the queue unchanged, and
    the slot must stay unavailable to other owners; and a free repeated
    inside a range merged with free neighbours on both sides must be
    refused, with `available` and the interval set unchanged, on dense and
    paged tables (RAL10, RAL15, RAL17). Building a second retiring
    allocator with a clock over a parent the first retires into is
    refused, in both builds; the sibling witnesses of the reviews of
    2026-12-22, two retiring allocators over one bitmap, therefore cannot
    be built (RAL10, RHI-D71). The bulk-reset witness of the review of
    2026-12-22: a retiring allocator over a two-slot bitmap retires slot 0
    at 7 with slot 1 allocated, and the bitmap's `deallocateAll` is called
    on the marked parent, then `deallocateAllAt` through the retiring
    allocator: each is refused with
    nothing changed, so slot 0 is not handed out again until the clock
    reaches 7 and it is collected, nor ever after `abandonAll`; its
    control collects first, then, once the clock reports 9, resets with
    `deallocateAllAt(9)` and hands out 0 and 1, each with the returned
    point 9; the same reset before the clock reaches 9 is refused with
    nothing changed. Its
    `available`, `empty` and `isLive` report each retired extent as RAL10
    says, before and after an `expand` that grows into a collected
    neighbour, whose returned point covers that neighbour's retirement
    (RAL6, RAL10, RHI-D71). Each route by which a unit becomes free without
    a retirement is followed by a reuse on another queue: a bulk reset,
    `deallocateAllAt`,
    through the retiring allocator with nothing outstanding, which returns
    the reset's point, and the reuse that waits for it is clean; a direct
    free, by a user without a clock, of a live extent in a parent it shares
    with the retiring allocator, and a unit retired by an earlier retiring
    allocator over the parent, destroyed before the second is built: for a
    unit that never had a point here, each returns none, the reuse that
    waits for nothing is a hazard, and the one that waits for the program's
    own last-use point is clean (RAL10, RHI-D79). A unit that already has a
    point keeps it through these routes, and the point is then older than
    its last use: slot 0 is retired at 3 and collected; a second user of
    the shared parent, without a clock, takes it, uses it at 8, observes 8
    and frees it; the retiring allocator hands it out with point 3, and a
    user on another queue that waits for 3 races the use at 8, a hazard,
    while one that waits for the program's 8 is clean. The same holds when
    the retiring allocator's own extent is freed directly in the parent and
    when the parent's owner resets it with nothing outstanding; the
    control, retirement and `deallocateAllAt` only, returns points that
    cover every use (RAL10, RHI-D82). Two retiring allocators with a clock, each over a statistics
    collector of its own that points to one bitmap: the collector defines
    a mark that claims the bitmap, so building the second is refused, in
    both builds; with a collector that defines no mark, the retiring
    allocator's recursive search over its members still claims the bitmap
    and the second is refused; one retiring allocator over a collector
    that defines a mark builds, its own search and the collector's mark
    claiming the bitmap once, and its retired extent counts once at the
    bitmap; and a member pointing to an allocator
    without `retirementMark` leaves the retiring allocator uncompiled
    (RAL3, RAL10, RHI-D80). Two retiring allocators with a clock, each over
    an allocator list whose factory makes statistics collectors of one
    bitmap, must not compile, since the list's spaces would reach a marked
    parent by reference after both were built; the control, the same
    collectors without the lists, builds the first and refuses the second
    (RAL10, RAL12, RHI-D83). Two retiring allocators with a clock, each
    over an allocator list whose spaces are statistics collectors of one
    bitmap, shared by reference, that defines no `retirementMark`, held in host memory behind
    the list's own pointer, must not compile; beside them, a retiring
    allocator over a list of plain bitmaps, which reaches no allocator by
    reference, compiles (RAL10, RAL12). A retiring allocator over a list
    whose spaces 1 and 2 stand on regions R1 and R2 of one GPU heap, with
    one user and no direct free: both spaces are emptied by collection and
    destroyed, their regions returning to the factory, and the next space 1
    is made on R2; its units still carry R1's points, so a user on another
    queue that waits for the returned point waits for R1's last use and
    races R2's, a hazard, while one that waits for the program's own
    last-use point of R2 is clean. Its
    controls, a factory that makes a new native heap for each space and one
    that always gives an index the same region, from a set of regions of
    its own, return points that cover every use (RAL10, RAL12, RHM10,
    RHI-D86). Two lists, each under a retiring allocator of its own with one user and
    no direct free, draw index
    `i` from one shared region `i`, never lent to both at once: list A's
    space 1 is dropped, list B's space 1 uses the region and is dropped,
    and A makes space 1 again; its units carry A's old points or none, so a
    user on another queue that waits for the returned point races B's use,
    a hazard. Its control, which gives each list a set of regions of its
    own, returns points that cover every use (RAL12, RHM10, RHI-D88). Two retiring
    allocators with a clock, each holding by pointer an allocator list
    whose spaces are statistics collectors of one bitmap, shared by reference,
    that defines `busyMark`, so that RAL18 refuses nothing here, and no
    `retirementMark`, must not compile, though each list carries its own
    mark, and a retiring allocator over a marked statistics collector held
    by pointer over such a bitmap must not compile either; the controls, a list of plain bitmaps held by
    pointer and a marked collector held by pointer over a marked bitmap,
    compile. A retiring allocator over a list of bitmaps whose bookkeeping
    comes from a pooled host allocator held by handle compiles, a host
    allocator being no range allocator (RAL4, RAL10, RAL12). A retiring
    allocator with a clock over a marked allocator type that holds a
    pointer to its own type compiles, the search visiting each type once
    (RAL10, RHI-D94). A retiring allocator with a clock over a fallback
    allocator holding one bitmap by value and then, by pointer, a bitmap
    of the same type, shared by reference, that defines `busyMark` and no
    `retirementMark`, must not compile, nor must the same members in the
    other order; and one over a combinator holding by pointer two parents
    of one marked type claims both, so a second retiring allocator with a
    clock over either is refused; one over a fallback holding by value two
    statistics collectors of one type, each over its own marked parent
    held by pointer, neither collector defining `retirementMark`, doubles that
    break RAL10's rule for a combinator on purpose, claims both parents too,
    the claims following values, not types (RAL10,
    RHI-D98). A segregator over two marked parents, one
    with a retired extent outstanding, and a statistics collector over a
    marked parent with one, are each reset with `deallocateAll`: each
    returns `false` with its parents, the live units and the statistics
    unchanged; the control, with nothing outstanding, resets (RAL10,
    RAL14). The witnesses of the
    composition probe a review ran on 2026-12-19 run too, against a
    two-slot binding: a placement hook that allocates through its own
    binding, then fails or throws; a release hook that allocates through
    its own binding, through a sibling binding over the same parent, or
    from the parent directly; and a release hook of an allocator list's
    space that allocates through the list while that space empties: each must halt before anything changes, in
    both builds, run in a child process whose halt the test expects, while
    the same hooks calling an unrelated allocator are legal (RAL18). The
    padding witness of the review of 2026-12-20 runs over a bump binding
    of 16 slots: A at [0, 1) and B at [1, 8), B freed, C aligned to 8 and D
    allocated, D and C returned, then B offered again; the second free of B
    is refused with `available` unchanged and B's object released once, and
    C's return, no longer the last allocation, is refused too. Its twin
    without the first free of B refuses the same frees, and in both D's return
    is accepted, releasing D's object once (RAL7, RAL17). The rollback witness
    of the review of 2027-01-02, in debug and optimized builds: over a
    one-unit parent that keeps its top behind a pointer and defines
    `deallocate`, a binding whose placement is refused, and one whose
    placement throws, each leave one unit free, and the next allocation, whose
    placement succeeds, gets it; the same parent without `deallocate` does not
    compile under a binding; the control, its top a field, is restored from
    the copy with the same results (RAL5, RAL11, RHI-D103).
29. **Allocation instrumentation** (in part). Allocation hooks on every
    domain — the host allocator, `malloc`, the backend's pools — count what
    recording, submission and presentation allocate, cold, warm and one past
    each reservation; the last must fail with `outOfMemory` before committing
    (RHG8). An acquire that finds every set of semaphores and fence in use
    passes no reservation: it makes a set (RHW2). One command past a pool's
    reservation, on a live device, leaves
    both `end` and the `submit` of its buffer returning that value and its
    completion point free to be submitted again; a pool made larger records
    the same commands and runs them (RHC11, RHQ14, RHI-D150). Two
    `beginCommands` past it, `a` and `b`, are ended in turn, and in a second
    run `a` twice: every `end` returns `outOfMemory`, and the debug mode is
    clean in both, commands recorded before and after included. A `submit`
    without waits that names one, both or one twice, ended or not, its
    completion point on a fresh timeline of a known initial value, returns
    `outOfMemory` with no native call where that point is greater, by no more
    than `maxTimelineStep`, and `invalidArgument` where it is not. A real
    buffer ended twice returns
    `invalidArgument` the
    second time, poisoned or not, with one API error, and so does a `submit`
    of a poisoned one not ended; a command after its first `end` is dropped,
    reported to the callback and one API error (RHG1, RHV4, RHI-D195). A copy
    between ranges of unequal size gives a buffer whose `end` returns
    `invalidArgument` (RHC7, RHC11, RHI-D189), and so do a pitch of each
    kind oracle 30 lists, a render pass without an attachment, with nine colour
    attachments, with a depth view as a colour attachment, with a colour view as the
    depth-stencil one, and with an area that is empty or leaves an attachment by one
    texel in x or in y, its offset at 2^32 − 1 among them, with a null view, and with
    one mip level and slice in two colour slots, by one view and by two, where
    array layer 1 in the second gives no failure, with two depth planes of one
    3D mip level (RHC3, RHI-D248, RHI-D250, RHI-D253), each command that names
    an object given a null one, but for a setter outside a pass, which changes
    nothing, and for a null depth-stencil view beside a colour attachment,
    which leaves that attachment out (RHG1, RHC3, RHI-D257), a pass begun
    inside another, an `endRenderPass` outside any, a pass left open at `end`, a
    segment that suspends included, where no native end is made (RHC10, RHI-D251), a
    second timestamp in one slot and one in a slot the pool
    lacks; a timestamp on a
    queue whose valid bits the test hides gives `unsupported` (RHC8,
    RHI-D237), told to the callback. At `allCommands` it gives no API error, and at `host`
    one, for the stage, as on a queue with valid bits, where the twin at
    `allCommands` is clean (RHC11, RHV8, RHI-D245). In a slot the pool lacks it gives
    `unsupported` too, with one API error at `allCommands` and two at `host`, and
    `invalidArgument` once the bits are shown again (RHI-D247). A `drawMesh` on a device
    whose mesh shading the test hides gives `unsupported`, with no API error after a
    vertex PSO of the pass's targets, one after a vertex PSO of others, and one with no PSO
    bound in the recording. Each check comes
    before the reservation: after a valid command, for the repeated timestamp its
    first write, has taken the last command slot of a real recording, the value
    is the same, and so is the number of API errors, and no native call is made,
    each case in a recording of its own. _Empty commands at the reservation's
    end:_ once valid commands, the binds and the pass's beginning among them,
    have taken the last command slot, each empty command of oracle 9 is clean,
    makes no native call, and leaves the recording unpoisoned and the space
    left as it was. For a dispatch and a copy the `end` then succeeds, where a
    dispatch of one workgroup in its place gives `outOfMemory`. A draw is
    recorded in a pool with space for exactly the pass, the `bindPso` in it
    and its `endRenderPass`: the `end` succeeds with the empty draw and
    without it,
    and with a draw of one vertex and one instance it returns `outOfMemory`.
    In the model, a heap that an empty command alone names, as a dispatch's
    root and as an index range, is destroyed clean before the pool's reset,
    while the destruction there of the PSO bound for it, or of the heap where
    the dispatch has one workgroup, is one API error (RHG1, RHG7, RHI-D259).
    An overflow buffer checks none of it.
    A slot written before a reset whose native begin fails is free again
    afterwards.
30. **Profile conformance** (in part). A submission's chain of suspended
    passes, captured and run on no driver, recorded in one command buffer and in
    two. Each of these is broken and is one error at the `submit`, which R2's
    model of the recorded commands classifies and the debug mode reports: a
    segment that resumes with none before it; one that suspends last in the
    submission, and the one that resumes it first in the next, an error of each;
    a copy, and a `setTextureDescriptorHeap`, between the two; one field of the
    second segment changed, among the render area, each load and store
    operation, a clear of red against one of green, the views' order, and a
    second view of the same subresource for the first. These are clean: one NaN
    with the same bits as both depth clears, and two that differ only in the
    stencil clear of a depth-only view, in the clear value of an attachment that
    loads, or in an extent of 0 × 0 against the one it stands for. So is a
    chain with a copy between two empty memory ranges between its segments.
    One with a `setScissor` there has the error of its place alone, and one
    with a dispatch of no workgroups the error of its missing PSO alone,
    whatever was bound before the pass (RHC4); with a `bindPso` recorded for
    that dispatch it has the chain's error alone. Each segment attaches
    textures that are initialized and ordered before it, and no broken chain
    adds a hazard (RHI-D269). Nor does one hide another's or leave accesses
    behind: A writes X; B, on the same queue, has a barrier, overwrites all of
    X, writes Y and ends with a broken chain on other textures; C, on another
    queue and with no wait, reads X and Y, each in a command of its own. The
    result is the chain's error and one hazard, A with C on X. With the chain
    whole, in a second run, it is two hazards, B with C on X and on Y. Both
    are captured. A submission
    of a broken chain with a poisoned buffer in it returns that buffer's value
    and adds no error (RHC5, RHI-D255). _Arguments:_ each creation, each write
    and copy of descriptors and each call on a queue or a timeline is given,
    one at a time and where it has such an argument, what it must refuse: a
    null handle that it names, a size of zero that RHG1 does not allow, an
    index one past the last, an offset whose sum with the size wraps, and a
    size past every limit. Each returns what RHG1 or its own requirement says,
    with no API error but a `submit`'s; no native call carries the bad
    argument or makes what was refused, but that the driver **may** be the one
    to refuse the size past every limit, and that native queries of limits and
    of memory requirements are allowed. Apart from these run the values that
    only look wrong, which succeed, with native calls or without: no
    general queues asked for, which opens one, a reservation of nothing, a
    copy of no slots and a level count of zero in a slot. What RHG1 makes a
    precondition, a null object that the call is made on, a destroyed handle
    and a value its type does not name, is no case here, and that no native
    call is made at all is checked where a requirement says so (RHG1,
    RHI-D257). A texture description whose memory
    requirements exclude the texture heap's memory; and each feature RHB1 and
    RHB16 require hidden in turn: each is refused as the requirement says, and
    never run. Each of RHB1's five optional features hidden
    in turn leaves a device that opens and reports it absent: no timestamps,
    no cube arrays in the format table, a `maxIndexValue`
    of at most 2^24 − 1, and a sampler with anisotropy and a PSO with a
    depth-bias clamp refused with `unsupported` (RHI-D189). An audit of device
    creation checks that
    every feature RHB1 or RHB16 lists for the selected path is enabled
    explicitly, not only reported. Two colour targets with different blend
    states draw on every path, beside a control whose targets share one;
    a captured device creation identical but for the missing
    `independentBlend` enable fails the audit before any native PSO is
    created (RHB1, RHB16, RHP5). An indirect draw of count two, whose
    records the shader tells apart by first instance, runs on every path
    and draws both records (RHC5, RHC6, RHM7, RHB1, RHB3, RHB16,
    RHI-D63). Copy pitches that are not a whole number of texel blocks, a row
    pitch of 4 on a 2×2 RGBA8 copy, a slice pitch that is not a multiple of the
    row pitch, one of 8 on the same copy with rows of 8, pitches that do not
    narrow to 32 bits, a row pitch of 2^31 bytes on a 1×2 RGBA8 copy,
    whose 2^29 texels narrow, and a copy whose last byte, computed in 64
    bits, lies past its range, each leave `end` returning `invalidArgument` with
    no native copy recorded, and are reported in the model, the pitch of 5
    among them as a case of its own, each decided before Metal splits a copy; a
    row pitch of 2^31 − 4 bytes passes the checks, and the legal twins read back
    equal on every path (RHC7, RHV4, RHI-D65). Row pitches one block below, at and one block above
    Metal's native limit for the format, each on a region of three rows, for
    `rgba8Unorm` and a compressed format where the device has one, upload and
    read back equal on every path; on Metal the recorded native copies show,
    at all three sizes, pitches the native copy takes, and above the limit
    more than one copy and no scratch memory (RHB19, RHI-D106, RHI-D152). The
    1×2 RGBA8 copy
    at 2^31 − 4 bytes runs natively where a heap that large can be made, and
    its native copies are checked in the model elsewhere.
31. **Slot kinds and fixed inputs** (in part). A slot written as sampled,
    rewritten as storage with a texture that has both usages, its old
    texture destroyed, then sampled; the reverse direction; an overlapping
    copy; and a failed rewrite, which leaves the slot's previous kind and view
    for the next use of that kind, a write of slices 1 to 6 of a cube array of
    twelve over a valid slot among them, and one of slices 6 and on, its count
    zero, over a slot it then replaces, each as a sampled and as a storage
    view where the device has cube arrays for that use
    (RHD8, RHI-D265): in the model each mismatched use is
    reported before dispatch, and a correct rewrite of the same kind reads
    the new texture on every path (RHD8, RHV4). A dispatch whose shader
    writes the first word of its own indirect arguments, a byte next to
    them, and the same write in a separate dispatch followed by a barrier:
    only the overlap is reported, in the model, and it is never executed
    (commands section 2, RHC6). So is a write into the index range that an
    indirect indexed draw is given, past the indices its record takes, and not
    one into the gap between two records at a stride of 32 (RHI-D260). Each
    check runs with an exact declaration
    that is correct, an exact one that is wrong, a conservative one and none:
    clean, one API error, one possible hazard, and incomplete coverage
    (RHV2, RHV8, RHI-D35). A draw declared conservatively over slots
    [0, 4096) of a heap that has written only some of them, one destroyed
    texture's slot among the rest, gives possible hazards and no API error;
    the same draw declared exactly over a written slot is clean (RHV4).
32. **The portable profile** (in part). Every expected value is computed on
    the CPU from [section 5 of the
    specification](./SPEC.md#_5-the-portable-profile), and every path runs
    the same cases. _Scene:_ into a 64×48 `rgba8Unorm` target with a
    depth-stencil attachment, one triangle of unequal sides wound
    counter-clockwise in the image near the top left and another wound
    clockwise near the bottom right, no pixel centre within 1/16 of a texel
    of an edge, through a viewport and a scissor that are off centre, at two
    depths, with 16-bit and with 32-bit indices. Each of the three cull modes
    leaves exactly the triangles it should, and the stencil values written,
    which differ for the front and the back, show the counter-clockwise one as
    the front in all three: for each value in turn, a later pass that loads
    the stencil draws the whole target in that value's colour under an equal
    test, and the colour target is read back, since the combined format is not
    copied (RHG9, RHG13). The same scene is drawn through a viewport that is
    the whole render area and through one that touches its far corner
    (RHI-D126). _Blend constants:_ the first draw of a
    pass, with no setter called, blends by the constant colour and writes as
    with zero; a pass that sets the constants is followed by one that does
    not and must write as the first (RHP6, RHG14). The depth-stencil state,
    the viewport and the scissor are checked in the same way. _Empty scissor:_
    between two draws that write, a third under a scissor of zero width, and a
    fourth of zero height at the area's far corner, change no pixel, and a PSO
    bound while the scissor was empty is the one the next draw uses (RHG13,
    RHI-D118). _Upload:_ a 5×3
    `rgba8Unorm` region goes to offset (2, 1) of a larger texture from rows 32
    bytes apart, the padding holding a value that must appear nowhere, then
    back to memory with another pitch, equal byte for byte (RHG10, RHC7).
    _Regions:_ in the model, for granularities of one block, of several and
    of zero and for a block format, an extent that ends at the level's edge
    off the granule is accepted, and the same extent short of the edge, an
    offset off the granule, one at the edge included, and a partial region
    under zero granularity are reported (RHV4); the accepted ones that a queue
    of the device can run are run. A texture copy whose two regions differ in
    extent is reported, and one between mip levels of different sizes, the
    same extent in both, gives the source's texels. So are, each as one error,
    a copy and a blit of two slices into one, a region that ends one slice
    past its texture's, one of slice 1 of a 3D texture, one of z from 1 of a
    2D texture, a copy and a blit between a 3D texture and a 2D array of as
    many layers, and a blit within one mip level of an array from slices 0 and
    1 into 1 and 2, whose twin into 2 and 3 is clean; a copy between the same
    slices is an error where the boxes overlap in slice 1 and clean where they
    do not. A region that breaks two of these rules is one error (RHG10,
    RHG11, RHV4, RHI-D262). _Depth:_ where the device reports the uses for 3D
    textures, a linear blit of a red and a blue plane, 1×1×2, into 1×1×1 gives
    half of each, a nearest one, its position being the boundary, either
    plane, and one of 1×1×2 into 1×1×4, its positions 0.25, 0.75, 1.25 and
    1.75, red twice and then blue twice where it is nearest, and red, 3/4 red,
    3/4 blue and blue where it is linear. A linear blit of planes 1 and 2 of a
    mip level of 8, red and blue among green ones, into one plane gives half
    of each too, with no green, and its twin from mip 1 of a texture of 16 the
    same; and a copy of planes 1 and 2 to planes 0 and 1 of another texture
    gives those planes (RHG11, RHG12, RHB19). _Rows:_ where the device copies
    1D textures of the format, a copy between one and the row at y = 2 of a 2D
    mip level four high, in each direction, gives the source's texels and
    leaves the other rows as they were. _Pairs:_ every pair of
    formats in RHG9's table, once as a copy and as a blit under each filter:
    those RHG10 and RHG11 allow give the CPU's texels, a nearest blit any
    texel RHG11 permits at a position on a boundary, and every other one, a
    nearest blit from
    `r32Uint` to `rgba8Unorm` among them, leaves `end` returning
    `invalidArgument` and the submission rejected (RHC11). _Conversion:_
    values halfway between two of a format's, 0, 1 and values outside 0–1,
    written and blended, in linear and sRGB targets, within RHG12. Each factor
    and operation is blended into a normalized, an sRGB and a 16-bit float
    target, and the stored component, read back, lies in RHG12's interval,
    computed in 64-bit floats from the values the shader received and the
    destination uploaded as codes or read back (RHI-D239). The four rows below,
    the destination given as 8-bit codes, or in units of 1/256 for float, run
    with each factor on one side and zero on the other, added, and with one on
    both sides under each operation; the alpha is blended and compared by
    itself:

    | Source | Its alpha | Destination | Its alpha | Constant colour | Constant alpha |
    | ------ | --------- | ----------- | --------- | --------------- | -------------- |
    | 0.25   | 0.5       | 192         | 32        | 0.875           | 0.375          |
    | 0.875  | 0.25      | 96          | 224       | 0.625           | 0.125          |
    | 0.5    | 0.875     | 224         | 128       | 0.25            | 0.75           |
    | 0.625  | 0.125     | 160         | 192       | 0.125           | 0.875          |

    Some row tells any two factors apart, but for those that are one alpha
    factor, and any two operations. Over black at an alpha of one half, a straight
    0.5 by the source alpha and a premultiplied 0.25 by one both give 0.25,
    where a product forgotten gives 0.5 and one made twice 0.125. White over
    black at one half gives the code 187 or 188 in sRGB, where blending the
    codes gives 128. A source of 2.2 × 10^−5 and an alpha of 0.999997 over a
    destination of 1 is one case, and so is a source of the largest value the
    format has, by one over zero, which comes out exact. In the model, a source of 1025 × 2^−22
    by one and a destination of 2020/2048 by one minus its alpha of 2021/4096
    accept the 16-bit float 0.50048828125, which arithmetic rounded to nearest
    at every step gives. The oracle computes with linear 8-bit codes, an sRGB
    target's alpha among them, in whole numbers, one minus a code, a product and a
    sum alike, and takes an exact sRGB colour from the decoded table, its
    complement in linear values, with no tolerance, which
    would hide a small input. On `r8Srgb` over black, a source of 1 with an alpha
    of 2^−10, by that alpha over zero, and the same with a constant alpha, accept
    the codes 0 to 13 and no other, in the model and, where the device blends the
    format, read back (RHI-D247). On a format of unsigned floats, over 0.75: a source
    of −0.5 by one plus the destination, and one of 0.5 by one minus a source
    alpha of 2 plus the destination, each give 0.25 in every component, and the
    minimum with −0.5 gives 0, in the model always and on a device that reports
    the format blended. White over black with a NaN in the constant alpha is
    unspecified by that alpha over zero, which the oracle says and no run checks,
    and exactly white by one over zero and as the maximum, where nothing uses the
    constant; a NaN source by zero is unspecified too (RHI-D244). Clears of
    `r32Uint`, and of each 8- and 16-bit integer
    format the device can clear, signed and unsigned, to a value above the range,
    2^32 among them, and to one below give the nearest end of it, 2.75 gives 2,
    −2.75 gives −2 in a signed one and 0 in an unsigned, a NaN 0, and a clear of
    `r32Uint` to 2^24 is exact; the value captured at the native call is already
    the saturated one, since a driver that saturates hides a missing step. So it is
    for a depth clear of each depth format the device has, to −1, 0, 0.5, 1, 2
    and a NaN, captured as 0, 0, 0.5, 1, 1 and 0 (RHI-D250). _Partial passes:_ a
    4×4 colour
    target, filled with blue, is given a pass at (1, 1) of extent 2×2 that clears to
    red and stores, with no draw: four texels read back red and twelve blue. The
    same holds where the target is mip 1 of an 8×8 texture. With an extent of 0×0
    and a second target of 8×8 filled and cleared alike, each has nine red texels
    and the rest blue. With a load, or a discard at either end, in place of the
    clear or the store, the twelve texels outside stay blue. In a pass suspended and
    resumed, its description a clear, what the first segment drew is there at the
    end. A depth and a stencil test that would fail let every fragment through in a
    pass without that aspect, and a state with the depth test off and the depth
    write on leaves the depth as it was (RHC3, RHB21, RHI-D250). Each
    row of RHG9 is also created, used and compared with the capability record.

33. **The Metal presenter** (planned). P1 and F1's present half name Vulkan's
    swapchain, semaphores, fences and extensions; this is their counterpart
    for RHW1–RHW9's Metal parts, and it is no trace of oracle 23. It runs under
    Metal API and shader validation, and every native call the presenter makes
    is recorded in order. Every creation and reattachment that gets to
    configure the layer sets its `pixelFormat` to `bgra8Unorm`, whatever it
    was before (RHW2, RHI-D191); one refused earlier, for a layer in use, a
    live device of its own or a size without area, configures nothing (RHW1,
    RHW3, RHW7, RHI-D193). A _request_ counts from the moment an acquire asks
    the acquisition thread for it until its answer, whenever the thread makes
    the call. In every run the thread makes one `nextDrawable` call for each
    request and none of itself, and each write of a property the presenter
    owns falls outside every request. An acquire expected to grant a lease is
    given `Duration.max`, since a slow thread may use up any other budget, or
    runs on a clock the test controls. One that returns `timeout` because its
    budget ran out does so no sooner than that budget after its entry. Each
    request is made after a check, later than the last pause or wait, that
    found the conditions RHW2 lists to hold, the device live among them (RHG3,
    RHW2, RHI-D228, RHI-D233).
    - _Acquisition, over a stand-in layer._ `nil` once, then a drawable:
      leased within the same acquire, after the first pause, and so with a
      finite budget on a clock the test controls, the answer coming before its
      end. `nil` at once and for ever: an acquire
      of 100
      ms returns `timeout`. Between each `nil` and the next request the
      acquire completes its pause, of 1, 2, 4, 8 and then 16 ms each time,
      however late the thread ran or the acquire woke; how many requests it
      makes is no verdict. No request is made after its return until
      another acquire asks. In a second run the thread is held before one of
      its calls until the acquire has returned: it then makes that one call,
      and no other. With a maximum of two, one drawable held as if
      on screen
      and the other's submission accepted but not presented for want of the
      display, an acquire makes requests answered by `nil` until that
      submission's point is reached during its wait, then releases the
      drawable and leases it, within the same call (RHI-D133). A loss marked
      by another thread while an acquire of `Duration.max` waits, in three
      runs: for a held-back answer, which stays held back while the acquire
      returns, and for a pause and for a point, the mark falling while no
      request is outstanding. Each returns `deviceLost` at once. A mark that
      falls in a pause or a wait for a point comes before the check that would
      follow, and no request is made after it; a request whose own check came
      before the mark **may** finish. An answer held back for 600 ms at least,
      and until budgets of 0, 5 and 50 ms have each timed out: one request is
      outstanding, the same throughout, and `Duration.max` leases its answer,
      without an unpinned wait. An answer for an
      older size, or asked for before a reattachment, is released unleased.
      The program's leases at the bound: `timeout` at once, no request made;
      accepted, unpresented drawables at the bound: a wait for a point, no
      request made before it. A
      texture handed back before its submission is observed is not leased
      until it is (RHW2, RHI-D120, RHI-D123).
    - _Resize._ With a request held back, an acquire of a new extent sets no
      property, times out, and later sets the size; on a layer that
      answers `nil` at once at the old size and would give a drawable at the
      new one, an acquire of the new size, made with no request outstanding,
      sets the size after no answer, and one made while the answer to a
      request of the old size is held back sets it after that answer, a
      drawable or `nil`, and after no other; each then leases; a lease of the
      old
      extent is presented after one of the new; 0 × 0 is `paused` with no
      native call of the acquire's and no request made, an older one
      outstanding or not, and a size the layer does not take is
      `invalidArgument`
      (RHW2, RHI-D121).
    - _Exits._ Each row of RHW9's Metal table, the rejected submission
      included, with the presenter's references to the drawables counted,
      those in its acquisition thread's autorelease pool included, so that the
      stand-in can hand a drawable out again once the presenter has released
      it and the stand-in has dropped its own; a
      loss injected before
      the loss mark is first read, between each pair of the calls of RHW4 and
      before the mark is last read: wait, commits and signal are all made or
      none is, in that order, `present` last or not at all. On both sides of
      that last reading, and with `present` paused before it returns, a loss
      is delivered by a commit's feedback, alone and followed by
      `quarantineDevice` from another thread. Each run checks three things
      apart: the point is returned in all; the presentation is device lost
      where the mark was set before the reading, and enqueued otherwise; and
      the presenter's reference is kept in the first case, through the drain
      or for good under quarantine, and given up exactly once in the others,
      when `present` has returned (RHQ15, RHW4, RHW9, RHI-D161). An empty
      `SubmitDesc` commits
      exactly once: an empty buffer with no wait and with one for an initial
      value alone, the barrier buffer with one for a signalled point, and the
      barrier buffer alone with both. A present of the two segments of a
      suspended pass, with a wait for a signalled point and then without,
      records one drawable's wait, the commits oracle 18 expects of that work,
      native or emulated, and one drawable's signal (RHB20, RHI-D140,
      RHI-D146). With several commits, the first one's feedback reporting a
      failure before the next is made stops none of those left: the device is
      marked lost, the submission stays accepted, no later commit, signal or
      point counts as done for it, and `present` is not called (RHW4, RHB17).
      An error in a late commit
      feedback leaves the returned
      outcomes as they were (RHW4, RHI-D122).
    - _Two windows._ One with every drawable leased does not delay the other;
      32 presenters on one device, the last refused with `outOfMemory` (RHW1).
    - _Loss._ A reattachment before the drain, refused at once with
      `deviceLost`, with a request held back and everything left as it was;
      one after it; one whose new
      device offers no residency set, which returns `unsupported` and leaves
      the presenter detached and a later one working; destruction before the
      drain, with the release of
      what it parked; and quarantine. Each has a lease held, a request
      outstanding and a submission running at the loss, and the outstanding
      answer is once a free drawable and once one whose texture that
      submission uses. Both share one end: untouched by the refused
      reattachment; released by one after the drain; parked with the rest by
      the destruction before the drain, and released with it after; retained
      with the rest, the layer included, under quarantine, where the record
      shows no native release at all (RHQ15, RHI-D141). No drawable, set or
      layer is released early. On a live device, destroyed with a ready borrow
      and a request outstanding, every submission but the used answer's
      observed complete before, a free answer is released without a wait for
      any point, once the answer is there, and a used one after its submission
      is observed. The same thread serves the presenter
      through every reattachment, a failed one included, and each destruction,
      and nothing else, joins it (RHW5, RHW7, RHB17, RHI-D133).
    - _Destruction on a live device_, with a ready borrow and leases of two
      generations held: the
      drawables are released, nothing is submitted, and their handles are an
      ended lease's (RHI-D117); a pass recorded with one, its pool kept,
      delays neither this nor a discard, is clean when the pool is reset and
      gives one error when it is submitted, with no native commit; left open,
      its pass closed, `end` after the lease's end makes no native call and
      returns success, `outOfMemory` where a command had exhausted the pool's
      reservation or, after an observed loss, `deviceLost`, as in P1, and P1's
      three controls of the order of checks hold: the draw in a pass left
      open, the loss observed just before the present, and the texture that
      only a dropped copy names. On a live device, the pool's reset then ends
      the native encoding before it resets the allocator, and the pool, its
      reservation returned, records and submits again (RHI-D130, RHI-D138,
      RHI-D145, RHI-D151).
    - _First use of a lease._ On a presenter created to allow copies, P1's
      sequence to the same texture again, each earlier lease discarded, or
      each presented, which the stand-in layer forces: cleared, copied and
      presented, with no `initializeTexture` and no wait for the earlier
      frame, is clean, as is a copy as the first access; without the barrier
      between the pass and the copy, one hazard, every call from the
      drawable's wait on captured (RHQ9, RHW2, RHI-D137, RHI-D148).
    - _A visible session._ One recorded run on an unlocked session with the
      window in view, with FIFO and with immediate. It _passes_ when, in each
      mode, the run stays clean under API and shader validation; every
      acquire, present and resize, and the window hidden and shown again,
      returns an outcome RHW2 and RHW9 allow, with leases granted again within
      two seconds of the window's return; at least one presented drawable
      reports a non-zero `presentedTime`; and the last frame, read back exact,
      is the one on the screen (oracle 7). That frame is a grid of blocks
      whose channels are each 0 or 1, and each block's centre in the
      screenshot must be nearer its own colour than any other of the eight,
      since the system converts colours for the display. It _fails_ when one
      of these is known to be false, whatever else could not be told: a
      validation error outranks a missing screenshot. Otherwise it is
      _inconclusive_ when the session was locked or the window covered, or no
      screenshot could be taken. What bounds the
      layer, the time a `nil` takes and each mode's pacing are recorded and
      decide nothing. Passing gates RHB14's default alone (RHI-D125,
      RHI-D134).

## 4. Evidence ledger

The runs are the T-numbers of [section 2](#_2-runs).

| Requirement     | Status     | Runs            | Evidence                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| --------------- | ---------- | --------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| RHG1            | partial    | R2a, R2b        | `GpuError`, `endCommands`, `createDevice`. R2a, R2b and R2c are the tests of `sparkles:rhi` that the stages A, B and C of slice R2 made, and R2c those of `sparkles:rhi-oracle` too: 515 and 4 tests pass with LDC and with DMD in debug, the first under AddressSanitizer too, 2027-01-02, on RADV (RX 9070 XT and 610M) and lavapipe of Mesa 26.2.5 with validation and synchronization validation on and silent (RHV6); on lavapipe they run in CI too; `rhi.vulkan.memory.failures`, `rhi.vulkan.memory.hostFull` (the host's memory fails at each request of each creation in turn), `rhi.vulkan.device.noRoomForNoIndices` (no device where its own heap cannot be made), `rhi.vulkan.memory.unmappedFailures` (a result with no code of its own is `driverError` and marks no loss), `rhi.vulkan.memory.badDescriptions`, `rhi.vulkan.queue.submit.refusals`, `rhi.vulkan.device.nullsAreNamed` (each call that returns null names the value of its failure to the diagnostics), `rhi.vulkan.commands.poison` and `rhi.vulkan.commands.overflow` (a recorded buffer's phase comes before its error, and a program's mistake before both), `rhi.vulkan.passes.empty` (a direct count of zero takes no room and leaves no record and no native call, past the reservation too, and after the recording's end it is the mistake that any command is), `rhi.vulkan.passes.emptyMeshUnsupported` (`unsupported` comes before a count of zero). Missing: an object of another device (RHI-D256) and a null handle that no device can report, which are the debug mode's (oracle 9)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHG2            | partial    | R2a             | `setDiagnostics`; `rhi.vulkan.seam.diagnosticThread` (the failing thread, before the call returns), `rhi.vulkan.seam.reentry` (a debug build stops a callback that calls back into the library, and one in a pinned call). Missing: a callback that suspends or waits on a `Condition` (oracle 12)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHG3            | partial    | R2a             | `Pinned`, `QueueState`, `registry`, `lockQueue`; `rhi.vulkan.pinned.everyLockingCall` (two fibers of one thread, for each call that takes a library lock), `rhi.vulkan.pinned.listsAreLocked` (the device's own lists change only under their lock), `rhi.vulkan.seam.queueZerosLock` and `rhi.vulkan.seam.lockedToThePublication` (the native call, its settlement and its publication inside one hold of the queue's lock, marked serialized by the hooks), `rhi.vulkan.seam.concurrentUse` (three threads record and submit while two make and destroy objects, under the layers' thread checks), `rhi.vulkan.device.queuesAndTimelines` (which native queue each of the device's queues is), `rhi.vulkan.inUse.quarantineConcurrently` (creations, queries and waits against a quarantine), `rhi.vulkan.retire.fibers.oneCallAtATime`, and under ThreadSanitizer `libs/rhi/tools/check-rhi-tsan.d` (submissions to several queues, one thread to each, heaps made and destroyed while ranges of another resolve, descriptor writes and copies, each silent, and each reported with a fault planted). Missing: two threads that submit to one queue under ThreadSanitizer, and the locks of a presenter. The device's own lists have a lock too, under the same rules                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| RHG4            | partial    | R2a, R2b        | `destroyTimeline`, `destroyDevice`; `rhi.vulkan.queue.loss.destroyOrder`, `rhi.vulkan.queue.loss.lavapipe`; views, pipelines, descriptor heaps and depth-stencil states destroyed on a lost device while a recording is inside them: `rhi.vulkan.inUse.recording`, `rhi.vulkan.inUse.descriptors`. Missing: nothing but the count of live objects detects a violation without the debug mode (oracle 8)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHG5            | partial    | R2a, R2b        | `DeviceCaps`, `deviceCaps`; `rhi.vulkan.device.caps.discrete`, `rhi.vulkan.device.caps.integrated`, `rhi.vulkan.device.caps.lavapipe`, `rhi.vulkan.device.optional` (what is hidden is reported absent), `rhi.vulkan.device.adjustedLimits` (limits no owned driver has, changed by the hooks), `rhi.vulkan.descriptors.capabilities` and `rhi.vulkan.pipelines.refusals` (what the record denies is refused). Missing: the field by field comparison with what `vulkaninfo` prints (oracle 16)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHG6            | partial    | R2a             | `createDevice`, `planFamilies`; `rhi.vulkan.device.refusal.namesEachRequirement` (each extension and feature of RHB1 hidden alone, and several at once), `rhi.vulkan.device.refusal.noDriver` (no Vulkan driver at all is `unsupported`), `rhi.vulkan.device.selection.passesOver` (a GPU that cannot be inspected is reported and passed over, and `outOfMemory` is returned where memory was what every one lacked; a list that grew is read again), `rhi.vulkan.device.refusal.systemMesa` (Mesa 25.2.6, which lacks the extensions), `rhi.vulkan.device.refusal.reasons`. Missing: the emulated path and Metal (oracle 16)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHG7            | partial    | R2a             | `Model`; `rhi.hazard.L2` and `rhi.hazard.L3.reuse` judge reuse on a model of the contract, and `rhi.vulkan.trace.L3` judges what the library recorded, a `submit` held after its native call included. Nothing in the library tracks uses without the debug mode; oracles 9 and 23 (L1, P1)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHG8            | partial    | R2a, R2c        | `reservePool`, `reserveQueue`; `rhi.vulkan.queue.reservations` (one past each reservation, and the same work after a reservation); the library's own allocations: `rhi.vulkan.seam.noAllocation` (recording, submitting, waiting, collecting). `rhi.vulkan.allocation.recording.discrete`, `rhi.vulkan.allocation.recording.lavapipe` (the host's allocator, every `malloc` of the process by its caller, and the driver's callbacks, over recordings, submissions and waits, cold and warm: none is the library's), `rhi.vulkan.allocation.onePast` (one past each reservation commits nothing). Missing: presentation (oracle 29)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHG9            | partial    | R2b             | `formatTable`; `rhi.vulkan.profile.formats.discrete`, `rhi.vulkan.profile.formats.integrated`, `rhi.vulkan.profile.formats.lavapipe` (the formats and uses the clause promises, each filled, filtered, stored or read where the record allows it), `rhi.vulkan.pipelines.formats`, `rhi.vulkan.descriptors.capabilities` (one it denies is refused). Missing: the other formats of the record, which only copies and blits use; Metal                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| RHG10–RHG11     | partial    | R2b             | `copyPairs`, `blitPairs`, `mipExtent`, `pairError`; `rhi.region.pairs`, `rhi.region.pairError` (slice counts, 3D with 3D alone, what two regions of one texture may share), `rhi.region.regionError.granule` (a granule of any size, and of whole levels), `rhi.region.regionError.granuleOfDepth`, `rhi.vulkan.textures.granularityOfTheQueue` (the granule is that of the pool's queue, on one made up), `rhi.vulkan.profile.pairs.discrete`, `rhi.vulkan.profile.pairs.integrated`, `rhi.vulkan.profile.pairs.lavapipe` (every pair of formats, run or refused), `rhi.vulkan.textures.copies.discrete`, `rhi.vulkan.textures.blits.discrete`, `rhi.vulkan.textures.withinOne.discrete` (a copy and a blit within one texture), `rhi.vulkan.textures.depths.discrete` (the planes of a volume, filtered and copied), `rhi.vulkan.textures.rows.discrete` (1D with a row of 2D), `rhi.vulkan.textures.refusals` (every region and pair the contract has no meaning for is refused in every build, one error to a command). Missing: a queue whose granularity is not one texel, which no owned driver has, and the debug mode's reports (oracle 9)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHG12           | partial    | R2b             | `rhi.vulkan.profile.conversion.discrete`, `rhi.vulkan.profile.conversion.integrated`, `rhi.vulkan.profile.conversion.lavapipe`, `rhi.vulkan.profile.blendTable.discrete` (each factor and operation, colour and alpha apart); every factor and operation lies in the interval of its steps, in normalized, sRGB, 16-bit and unsigned float targets (`rhi.vulkan.profile.blendFactors.discrete`, `rhi.vulkan.profile.blendFactors.integrated`, `rhi.vulkan.profile.blendFactors.lavapipe`), an interval that `rhi.vulkan.profile.blendInterval` computes without a tolerance and checks against random orders of rounding; every integer format is cleared, and saturates to its width before the driver sees it (`rhi.vulkan.passes.clearValues`), and so does a depth clear, whose fraction stays (`rhi.vulkan.passes.depthClearValues`, `rhi.vulkan.textures.depthClears.discrete`). Missing: clears of signed integer formats, of which the library has none                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHG13–RHG14     | partial    | R2b             | `rhi.vulkan.profile.scene.discrete`, `rhi.vulkan.profile.scene.integrated`, `rhi.vulkan.profile.scene.lavapipe` (each culling, the stencil side it leaves, both index widths), `rhi.vulkan.profile.emptyScissor.discrete`, `rhi.vulkan.profile.passStart.discrete` (viewport, scissor, depth, stencil and blend constants at each pass), `rhi.vulkan.passes.start` (the same, set natively in every segment), `rhi.vulkan.profile.depthBias.discrete`. Missing: Metal; oracle 32                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHM1            | verified   | R2a             | `createGpuHeap`; `rhi.vulkan.memory.heaps.discrete`, `rhi.vulkan.memory.heaps.integrated`, `rhi.vulkan.memory.heaps.lavapipe`, `rhi.vulkan.memory.failures` (an empty heap, with its error), `rhi.vulkan.memory.smallMemoryHeap`, `rhi.vulkan.queue.copies.discrete`; only copies reach the addresses until pipelines exist                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHM2            | partial    | R2a             | `rankMemoryTypes`; `rhi.vulkan.memory.rankMemoryTypes`, `rhi.vulkan.memory.fallsBack`, `rhi.vulkan.memory.smallMemoryHeap` (a memory heap smaller than the request is never asked, on an injected layout), `rhi.vulkan.queue.copies.integrated` (upload, `gpuOnly`, readback). `readbackCached` names the type tried first, so a heap that fell back may be uncached. Missing: a non-coherent GPU, and a measured speed of each type                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHM3            | partial    | R2a             | `GpuHeap`, `destroyGpuHeap`; `rhi.types.GpuHeap.range`: copies alias by construction; nothing detects a second destroy without the debug mode                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHM4–RHM5       | partial    | R2a             | `maxLiveHeaps`, one less than the driver allows, whose one is the device's own; `rhi.vulkan.device.adjustedLimits` (a driver's limits on the number of allocations and on the size of one are reported, and a heap past the first is `outOfMemory` without a native call), `rhi.vulkan.device.caps.lavapipe` (absent where the driver names none). No owned driver has such a limit, so the test lowers it. Missing: RHM4's report, which is the debug mode's; oracles 9 and 10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHM6            | verified   | R2a             | `createTextureHeap`: a heap of the size asked, with no CPU address in its type; `rhi.vulkan.memory.placement.discrete`, `rhi.vulkan.memory.failures`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHM7            | partial    | R2a             | `getTextureSizeAlign`, `createTexture`, `offers`; `rhi.vulkan.memory.placement.discrete`, `rhi.vulkan.memory.placement.integrated`, `rhi.vulkan.memory.placement.lavapipe` (every aligned offset succeeds, any other is null, `textureHeapAlignment` a multiple), `rhi.vulkan.memory.refusedByTheRecord` and `rhi.vulkan.memory.offers` (a use `formatTable` denies is refused), `rhi.vulkan.memory.images` (the native creation, format list included, and the offset each image is bound at), `rhi.vulkan.memory.badDescriptions`. Missing: a description whose memory requirements exclude the heap's memory, which no owned driver has (oracle 30)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RHM8            | partial    | T1–T3, R2b      | `initializeTexture`; `rhi.vulkan.textures.initialize.native` (the native barrier names the transfer stage alone and every subresource and aspect, and publishes nothing, so synchronization validation sees a program that omits either barrier). Every texture test orders its first use after the initialization. Missing: nothing detects a violation without the debug mode, and nothing exempts a lease's texture (RHI-D137); oracles 23 (P1) and 33                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| RHM9            | partial    | T6, R2b         | `rhi.vulkan.textures.alias.discrete`, `rhi.vulkan.textures.alias.integrated`, `rhi.vulkan.textures.alias.lavapipe`: the old texture's last read, a barrier, the new one's initialization, and the old one only destroyed after it. The library's corpus makes the two textures anew in each iteration (`rhi.vulkan.corpus.alias.discrete`), and its model finds the one that is not initialized (`rhi.vulkan.corpus.broken`). The prototype's scenarios ([`scenarios.d`](../../research/rhi/experiments/p3-sync/src/scenarios.d)) reuse a texture after another was initialized over it, which the clause forbids; their broken variants never corrupted RDNA 4, so hardware cannot confirm the rule                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHM10           | partial    | T4, T10         | `TexturePlacement`, `TimelineClock`, `Retiring`; the repeat runs on lavapipe and RADV; retiring a texture and its slots in one call that queues all or none is not exercised (oracle 14); no free takes the texture's views (RHI-D129); no release has an abandonment action (RHI-D30); no allocator returns the points a reuse on another queue waits for (RHI-D67), and nothing requires each texture heap to be a new native heap or the same bytes for its index, which nothing else uses between (RHI-D86, RHI-D88); oracle 8                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHD1–RHD2       | verified   | T1–T3, T12, R2b | `createTextureDescriptorHeap`, `createSamplerDescriptorHeap`, `writeTextureDescriptor`, `copyTextureDescriptors`; `rhi.vulkan.descriptors.heaps.discrete`, `rhi.vulkan.descriptors.writes.discrete`, `rhi.vulkan.descriptors.writes.integrated`, `rhi.vulkan.descriptors.writes.lavapipe` (each part of a description, and no neighbour changed), `rhi.vulkan.descriptors.copies` (overlapping ranges in both directions against a model), `rhi.vulkan.descriptors.refusals`, `rhi.vulkan.descriptors.capabilities`, `rhi.vulkan.slots.filters.discrete`. The emulated path and Metal on the prototype only: `nga.shaderAbi.rootLayoutPointersDescriptorSlots` on lavapipe, Metal and KK, and on MVK only with `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`: its 4,000-slot sampler heap is past MVK's reported 1,212-descriptor set                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHD3            | partial    | R2b             | `rhi.vulkan.descriptors.failedWrite` (each native failure, before and after the driver wrote: the value, the callback, and the slot's bytes unchanged, which a copy then takes), `rhi.vulkan.slots.kinds.discrete` (a shader reads what was there). Missing: the emulated path and Metal; oracle 10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHD4            | partial    | T6, R2b         | `rhi.vulkan.slots.kinds.discrete`, `rhi.vulkan.slots.kinds.integrated`, `rhi.vulkan.slots.kinds.lavapipe`: slots rewritten between submissions, the textures they held destroyed. `rhi.vulkan.traces.L3.slot.discrete` (a slot rewritten before the submission that reads it, its old texture gone). Missing: a rewrite while accepted work may read the slot, which only the debug mode can report                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHD5            | partial    | T1, T12, R2b    | `rhi.vulkan.ported.shaderAbi.concurrentDisjointSlots.discrete`, `rhi.vulkan.ported.shaderAbi.concurrentDisjointSlots.integrated`, `rhi.vulkan.ported.shaderAbi.concurrentDisjointSlots.lavapipe`: four threads write and copy their own slots, checked in the shader; the heap's state has no shared word that changes, and ThreadSanitizer finds no race in `libs/rhi/tools/check-rhi-tsan.d`, whose threads copy from one source. Missing: the emulated path, whose prototype changes a view's reference count outside its lock (`copyEmulatedTextureDescriptors`, `releaseView`), a race the library must not repeat (oracle 24)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHD6            | verified   | R2b             | `setTextureDescriptorHeap`, `setSamplerDescriptorHeap`; `rhi.vulkan.slots.switchedHeap.discrete`, `rhi.vulkan.slots.switchedHeap.integrated`, `rhi.vulkan.slots.switchedHeap.lavapipe`: another heap of each kind within one command buffer, and one kept across a render pass                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHD7            | unverified | T3              | `probe.gpuav.pastTheSet`, `probe.gpuav.unwrittenSlots`: the layer misses an index past one heap; no debug mode                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHD8            | partial    | R2b             | `rhi.vulkan.slots.kinds.discrete`, `rhi.vulkan.slots.kinds.integrated`, `rhi.vulkan.slots.kinds.lavapipe`: a slot serves as what it was last written as, in both directions, and a copy takes the kind along; `rhi.vulkan.slots.aspects.discrete`, `rhi.vulkan.slots.aspects.integrated`, `rhi.vulkan.slots.aspects.lavapipe` (depth and stencil, each through its own slot); `rhi.vulkan.descriptors.refusals` (a kind the texture has no usage for), `rhi.vulkan.descriptors.capabilities` (a view format that lacks the use, `unsupported` where only this device lacks it; a cube view, sampled or storage, that does not start at a whole cube or hold whole ones). Missing: a shader that reads a slot as the other kind, or one whose texture is gone, which the debug mode reports (oracles 9 and 31)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHP1            | partial    | R2b             | `inspect`; `rhi.spirv.inspect.truncated` (every length shorter than the whole), `rhi.spirv.inspect.refusals`, `rhi.vulkan.pipelines.binaryMismatch` (no module, a truncated one, no such entry point, another stage, a capability no heap module has: null, with the reason, and no native call). Missing: a device on another path; oracle 11                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHP2            | verified   | T1, T11, R2b    | `createRasterPso`, `createComputePso`; `rhi.shaders.interface` (the root at set 0 and binding 0, and nothing else bound, in every module), `rhi.vulkan.ported.rootData.discrete` and `rhi.vulkan.ported.rootDataStorage.discrete`, `rhi.vulkan.ported.rootDataStorage.integrated`, `rhi.vulkan.ported.rootDataStorage.lavapipe` (the same root read as a uniform block and as a read-only storage block), `rhi.vulkan.ported.shaderAbi.discrete`, `rhi.vulkan.ported.shaderAbi.integrated`, `rhi.vulkan.ported.shaderAbi.lavapipe`; [P5's target ABI](../../research/rhi/experiments/p5-d-shaders/README.md#the-target-abi)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHP3            | partial    | T1, T11, R2b    | `assertWire`, `slangOf`; `rhi.wire.wireError`, `rhi.wire.pointees` (what a pointer leads to is checked too, at any distance, and no two structs share a name), `rhi.wire.cycles`, `rhi.wire.slangOf`; `rhi.shaders.unchanged` (the declarations the shaders include are those of the D structs, and the hashes of each module and of all it was compiled from are the recorded ones; it needs no tool and never skips), `rhi.shaders.current` (each module is compiled again and compared, where `slangc` is), `rhi.shaders.interface` (the offsets in each module against the struct's), `rhi.vulkan.ported.steps.discrete` (elements of three floats lie 12 bytes apart), `rhi.vulkan.ported.chain.discrete` (a shader follows a pointer to its own struct). Missing: Metal, whose triples no test reads, and a D shader module that is compiled again, which needs P5's compiler; oracle 26                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHP4            | partial    | R2b             | `rhi.spirv.inspect.workgroupSize` (each way a module records it, and one that holds a specialization constant refused), `rhi.vulkan.pipelines.workgroups` (of a compute, a task and a mesh stage: stated, partly stated, different, left out, and unrecorded), `rhi.vulkan.pipelines.workgroupLimits` (when a size is within a limit, on each side and in all invocations), `rhi.vulkan.pipelines.limitsOfEachStage` (past its own stage's limits it is `unsupported`), `rhi.vulkan.pipelines.binaryMismatch`, `rhi.vulkan.pipelines.meshWorkgroups`. Missing: Metal, whose binary does not record a size (oracle 11)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| RHP5–RHP6       | partial    | R2b             | `rhi.vulkan.profile.stripAndList.discrete`, `rhi.vulkan.profile.independentBlend.discrete`, `rhi.vulkan.profile.blendConstantErase.discrete`, `rhi.vulkan.profile.blendTable.discrete`, `rhi.vulkan.pipelines.refusals`, `rhi.vulkan.pipelines.meshStages`, `rhi.vulkan.passes.mesh.discrete` and the same scenes on the integrated GPU and lavapipe. Missing: Metal; oracle 13                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHP7            | partial    | R2b             | `createDepthStencilState`; `rhi.vulkan.profile.depthStencilStates.discrete`, `rhi.vulkan.profile.depthStencilStates.integrated`, `rhi.vulkan.profile.depthStencilStates.lavapipe`: states made before the recording and switched within a pass, whose two faces differ and are both drawn; `rhi.vulkan.profile.stencilEnds.discrete` (each operation at both ends of its range). Missing: Metal                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHP8            | partial    | T11, R2b        | `rhi.vulkan.ported.rootData.dShader.discrete`, `rhi.vulkan.ported.rootData.dShader.integrated`, `rhi.vulkan.ported.rootData.dShader.lavapipe`: a D shader binds as Slang's for buffers on the heap path; no D textures, and no emulated-path or Metal D modules; oracle 17                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHP9            | partial    | T3, T5, T12     | The emulated-path headers and SPIR-V of [P4a's shader ABI](../../research/rhi/experiments/p4a-kosmickrisp/README.md#the-shader-abi); oracle 17. With every index non-uniform, the tests and P2's frames pass on RADV and lavapipe (T12); KK and MVK ran the shaders before that marking and must run them again. P1's emulated shader ABI module marks two index sums and one sampled operand, and no audit follows a descriptor to the operand Vulkan requires the mark on (RHI-D63)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| RHP10           | verified   | T2, T5          | [The Metal backend](../../research/rhi/experiments/p1-nga-port/src/nga/metal/backend.d); P1's tests and P2's frames on Metal; oracle 17                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHP11           | partial    | R2b             | `rootAlignment`; `rhi.vulkan.passes.arguments` (each draw and dispatch pushes its root, a null one too), `rhi.vulkan.slots.kinds.discrete` (roots at the least alignment the record allows), `rhi.vulkan.passes.roots` (a null, misaligned or foreign root against a CPU oracle, never run), `rhi.shaders.indices` (the address arithmetic of the modules at the indices about 2^31, which only one compiled for `largeIndices` has right). Missing: the report of a null or misaligned root that a shader reads, which is the debug mode's, and for which each PSO keeps its `readsRoot` (`rhi.vulkan.pipelines.readsRoot`); a native run past 2^31, for which no owned driver makes a heap of 8 GiB (`rhi.vulkan.ported.largeIndices.discrete` skips); oracle 26                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHP12           | verified   | R2b             | `atomics32`; `rhi.vulkan.slots.atomics.discrete` (a compute-only queue too), `rhi.vulkan.slots.atomics.integrated`, `rhi.vulkan.slots.atomics.lavapipe`: every operation, its result and what each invocation got; `rhi.shaders.interface` (their scope and ordering in the module)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHC1–RHC2       | partial    | T1–T3, R2a, R2b | `createCommandPool`, `resetCommandPool`; `rhi.vulkan.trace.L3` (a pool stays in use until the submission naming it returns and its point is reached), `rhi.vulkan.inUse.submit`, `rhi.vulkan.ported.renderContinuation.discrete` (a thread and a pool for each segment, and the pools used again). Nothing detects a violation without the debug mode (oracle 23, L3)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| RHC3            | partial    | T1–T3, R2b      | `beginRenderPass`; `rhi.vulkan.passes.bounds` (none, nine, an empty area, one past the smallest attachment, and the default area), `rhi.vulkan.passes.subresources` (two slots on one subresource, every depth of a volume's level being one), `rhi.vulkan.passes.ignoredFields` (each field the clause ignores, set to anything, gives the driver the same native call in every segment), `rhi.vulkan.passes.depthClearValues`, `rhi.vulkan.textures.stencilAlone.discrete`, `rhi.vulkan.passes.attachments` (the load and store of each aspect, and integer clears), `rhi.vulkan.passes.start`, `rhi.vulkan.passes.settersOutside` (no effect, and no room taken), `rhi.vulkan.profile.passStart.discrete`. Missing: Metal, whose area the library must hold itself (RHB21)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHC4            | partial    | T2, R2b         | `rhi.vulkan.passes.bindPso`. Metal requires the rebind after a pass and the Vulkan backend accepts a dispatch without it; no check for a missing PSO, or for its kind or targets against the pass, without the debug mode (oracles 9 and 29)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| RHC5            | partial    | T1–T3, R2b      | `rhi.vulkan.ported.renderContinuation.discrete`, `rhi.vulkan.ported.renderContinuation.integrated`, `rhi.vulkan.ported.renderContinuation.lavapipe`: segments recorded on several threads and submitted together, in order, with one description. A model finds a broken chain at its submission, over the whole sequence of commands: `rhi.vulkan.chains` (a segment missing, out of order, with another description, or with any command between two; empty commands and setters break none; a submission whose chain is broken adds no access and hides no older one). It is the tests' own: the library detects no violation without the debug mode (oracle 30)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHC6            | partial    | T1–T3, R2b      | `drawIndexed`, `drawIndirect`, `drawIndexedIndirect`, `dispatchIndirect`; `rhi.vulkan.ported.commandAddresses.discrete` (offsets and strides), `rhi.vulkan.profile.indirectCountTwo.discrete`, `rhi.vulkan.passes.arguments` (the default stride for each, and the width of the record for a single one), `rhi.vulkan.passes.empty` (no record is no command), `rhi.vulkan.passes.noIndices.discrete` (an indirect draw over no indices), and the same on the integrated GPU and lavapipe; `rhi.arguments.indices` and `rhi.arguments.records` (an index range too short, a record past its bound and a stride, on a model and only there). Missing: a range across heaps (RHM4) or off its argument's alignment, and a shader write over its own command's index data or indirect arguments, which are the debug mode's; oracle 31                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHC7            | partial    | T1, R2b         | `copyMemory`, `copyMemoryToTexture`, `copyTextureToMemory`, `copyTexture`, `blitTexture`; `rhi.vulkan.passes.empty` (a copy of no bytes records nothing), `rhi.region.texelLayout` (each pitch oracle 30 names, and its legal twin), `rhi.vulkan.textures.copies.native` (what reaches the driver), `rhi.vulkan.textures.pitchRoundTrips.discrete`, `rhi.vulkan.profile.upload.discrete`, `rhi.vulkan.profile.longRows.discrete` (pitches about Metal's longest), `rhi.vulkan.profile.longestRow.discrete`, `rhi.vulkan.profile.longestRow.lavapipe` (the pitch of 2^31 − 4 bytes), `rhi.vulkan.textures.refusals`. Missing: the copies on Metal (oracle 30), and the report of a misaligned address, of an empty range too, which is the debug mode's (slice R3; oracle 9)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHC8–RHC9       | partial    | T2, T3, R2b     | `writeTimestamp`, `readTimestamp`; `rhi.vulkan.timestamps.order.discrete` (a compute-only queue too), `rhi.vulkan.timestamps.order.integrated`, `rhi.vulkan.timestamps.order.lavapipe`, `rhi.vulkan.timestamps.stages` (one native stage for each, the late tests for `depthStencilTests`, RHI-D113), `rhi.vulkan.timestamps.refusals` (`host`, several stages, a stage the queue lacks, a slot written twice, and `unsupported` whatever the slot and the stage on a queue without valid bits), `rhi.vulkan.timestamps.noMesh.discrete` (a stage the device lacks), `rhi.vulkan.timestamps.absent` (an unwritten slot, a zero, one not there, a failed or lost read, and a slot of an earlier recording), `rhi.vulkan.timestamps.failedBegin` (one whose recording did not begin), `rhi.vulkan.timestamps.reserve` (a reservation that fails leaves no slots). Missing: a copy-only queue, which no owned driver has; `probe.timestamps.insideRenderPass` reproduces KK's zeros on the prototype                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RHC10–RHC11     | partial    | R2a, R2b        | `endCommands`, `beginCommands`; `rhi.vulkan.commands.poison` (the first failure stays and `end` gives it), `rhi.vulkan.commands.overflow` (past the reservation each `end` is `outOfMemory`, the commands vanish, and a `submit` takes the buffer's error only once all its arguments are in order), `rhi.vulkan.queue.reservations`, `rhi.vulkan.textures.refusals` (a refused command takes no room, and a poisoned buffer looks at no handle), `rhi.vulkan.passes.nesting` (a pass begun within a pass, one ended that is not open, and a recording ended with one open, which reaches no native end), `rhi.vulkan.textures.computeQueue`, `rhi.vulkan.slots.atomics.discrete` (commands a compute-only queue may record). Missing: reports of a command recorded where RHC10 forbids it (RHI-D78), which are the debug mode's; oracles 9, 10 and 25                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHS1, RHS3–RHS6 | partial    | T6, R2a, R2c    | `barrier`; every correct variant of [`scenarios.d`](../../research/rhi/experiments/p3-sync/src/scenarios.d) correct on RADV (200 iterations) and lavapipe (50, without the cross-queue scenarios: lavapipe has no compute-only queue); the corpus never ran on Metal or KK. The stage-exact visibility of RHS1, and a barrier ordering against an earlier submission to its queue (RHI-D68), are checked by no prototype; P3's `Tracker` chains barriers by intersecting scopes, as RHS1 requires (RHI-D56), and accepts a fragment read made visible to the vertex stage only (oracle 25); no prototype computes effective stages or access kinds, from the device or from the queue (RHI-D74, RHI-D78), and none checks what a timeline wait reaches in later submissions or across another timeline's prefix (RHI-D70, RHI-D75). In `sparkles:rhi`, for buffers: `effectiveScope`, `chains`; `rhi.stages.effectiveScope.dropsWhatTheQueueLacks`, `rhi.vulkan.queue.copies.discrete` (a barrier against an earlier submission, and the one to the host), `rhi.vulkan.queue.twoQueues.join`, and the stage-exact visibility and the reach of waits on a model of the contract, `rhi.hazard.S1`, `rhi.hazard.S3`, `rhi.hazard.L3.observations`. What Vulkan is given for each stage and access kind is checked against a table written by hand (`rhi.vulkan.convert.everyStageAndAccess`), and so is the order of every two stages (`rhi.stages.chains.everyPair`); the model agrees with a second one, which tries every chain, on 150,000 random programs (`rhi.hazard.enumerated`). The corpus (a test for each scenario and GPU, as `rhi.vulkan.corpus.computeRaw.discrete` and `rhi.vulkan.corpus.crossQueue.integrated`, and repeated in `rhi.vulkan.corpus.stress.discrete` and `rhi.vulkan.corpus.stress.lavapipe`) and the traces S1 to S5, L2 and L3 (`rhi.vulkan.traces.S1.discrete` and the others of that name) run natively and give what the host expects; where a driver lacks the queues, as lavapipe does, the test is skipped and says so. A model judges the accesses the library recorded, those of a native run before it is submitted, and every broken variant (`rhi.vulkan.corpus.broken`, `rhi.vulkan.traces.model.S1`), and no broken one reaches a driver; the model takes a texture by mip level and array layer, its aspects and depths one (`rhi.hazard.subresources`, `rhi.trace.judge.textures`), and judges a barrier's stages and access kinds as they were given, before the queue drops any (`rhi.trace.judge.barriers`, `rhi.vulkan.traces.barriersAsGiven`); `rhi.vulkan.traces.chains.discrete` (oracle 25's chains through a stage that does nothing), `rhi.vulkan.traces.offered` and `rhi.vulkan.traces.offered.masks` (what a queue leaves of a barrier) |
| RHS2            | partial    | T2, R2c         | On a model of the contract alone: `rhi.hazard.passes` (the operation that begins a pass, its draws and the one that ends it, each in order within the pass and its segments, with and without a draw, and each against what is outside), `rhi.hazard.S1.loadedTarget`, and `rhi.vulkan.traces.model.S1`, whose broken variants name only one of a loaded target's two accesses. Nothing reports a barrier inside a pass without the debug mode (oracles 9 and 25)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RHS7            | partial    | T6              | As RHS1, `sparkles:rhi` included: RADV and lavapipe only; Metal and KK are the gap                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHQ1, RHQ4      | partial    | R2a, R2c        | `waitTimeline`, `queryTimeline`; `rhi.vulkan.timelines.waits` (timeouts that are negative, zero, nearly endless and endless, for a value that nobody signalled, and a loss that ends the last), `rhi.vulkan.device.caps.discrete` (the order of queues), `rhi.vulkan.queue.wait.timeouts`, `rhi.vulkan.queue.observe.contradictions`, `rhi.observation.judge.bound`, `rhi.hazard.S3` (what a point covers, on the model). Missing: a copy-only queue, which none of the three devices offers, a reserved present queue, and the deferred destruction of a semaphore a present names (RHI-D57)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHQ2            | verified   | R2a             | `submit`; `rhi.vulkan.queue.submit.order` (four command buffers, a barrier in a later one against an earlier), `rhi.vulkan.queue.twoQueues.join` (an empty submission joins, and its wait serves the next)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHQ3            | partial    | R2a, R2c        | `submit`, `PendingWaits`; `rhi.vulkan.timelines.largest` (the largest value a timeline may hold, made, signalled and waited for, and the next refused), `rhi.vulkan.timelines.nobodySignals` and `rhi.vulkan.timelines.distances` (the errors of a submission counted by its points, both where two of one are too far apart), `rhi.vulkan.timelines.random` (random submissions, the library against that model), `rhi.vulkan.queue.submit.refusals`, `rhi.vulkan.queue.submit.maxTimelineStep` and `rhi.vulkan.queue.submit.stepFromPendingWaits` (against a lowered limit; the distance to a pending wait counts), `rhi.vulkan.queue.submit.randomStep` (random signals and waits against the exact rule: nothing past the limit is accepted, and a signal within it is refused only if it goes past the limit from a wait made since the host last saw every waiting submission complete), `rhi.vulkan.queue.submit.stepAgainstAHeldSubmit` (a wait counts from before its native call), `rhi.vulkan.queue.submit.refusedWaitsAreGone` (a refused submission, whatever refused it, leaves no wait behind), `rhi.vulkan.queue.submit.oneOfTwoThatConflict` (of a signal and a wait too far from it, made at once, exactly one is accepted), `rhi.vulkan.queue.twoQueues.join` (another queue's timeline is refused). Missing: the gated queue on two real queues, and the retiring allocator's points, of oracle 27                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RHQ5            | partial    | R2a             | `rhi.vulkan.queue.loss.discrete`, `rhi.vulkan.queue.loss.integrated`, `rhi.vulkan.queue.loss.lavapipe` (every call, and none reaches the driver), `rhi.vulkan.queue.loss.native`, `rhi.vulkan.queue.loss.endsAWait`, `rhi.vulkan.queue.loss.atAReading` (a loss or a quarantine just before and just after a reading of the mark), `rhi.vulkan.queue.observe.contradictions`. A wait looks for another thread's loss every 20 ms. Missing: the presenter's calls                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHQ6            | partial    | R2a             | `waitIdle`, `reserveQueue`; `rhi.vulkan.queue.waitIdle.fails`, `rhi.vulkan.queue.observe.idleAsksEveryTimeline`, `rhi.vulkan.queue.reservations` (on a lost device), `rhi.vulkan.queue.loss.native`, `rhi.vulkan.queue.observe.contradictions`; injected loss only, never a real hang                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| RHQ7            | verified   | R2a             | `deviceGeneration`; `rhi.vulkan.device.generation`, `rhi.vulkan.queue.loss.lavapipe`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHQ8            | partial    | R2a, R2b        | `NativePart`, `releaseNative`, `discard`; `rhi.vulkan.queue.loss.destroyOrder` (a texture and its heap, the drain in each gap), `rhi.vulkan.pinned.everyLockingCall` (what a creation had made when it met the loss), `rhi.vulkan.queue.loss.discrete`, `rhi.vulkan.queue.loss.destroyUndrained`, `rhi.vulkan.inUse.recording` (views, PSOs and descriptor heaps, released by the drain after the loss). Missing: presenters                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| RHQ9            | partial    | R2a             | `TestHooks`; what reaches the driver, taken from the native structures: `rhi.vulkan.seam.capturedSubmit`, `rhi.vulkan.trace.recording`, `rhi.vulkan.memory.sharing` (which queue families), `rhi.vulkan.memory.images`, `rhi.vulkan.device.queuesAndTimelines` (queue handles, a timeline's initial value); locks with their attempts: `rhi.vulkan.seam.lockedToThePublication`, `rhi.vulkan.seam.queueZerosLock`, `rhi.vulkan.pinned.listsAreLocked`; timeouts as converted and as cut: `rhi.vulkan.queue.wait.timeouts`; a clock the test moves while a wait sleeps: `rhi.vulkan.timelines.nobodySignals`; each reading of the mark by name, under the lock over the device's lists too: `rhi.vulkan.queue.loss.atAReading`; `rhi.vulkan.seam.withheldValue`, `rhi.vulkan.seam.capturedRecording`, `rhi.vulkan.queue.waitIdle.fails`. Missing: present fences, leases, the window system's stand-in, and a lock attempt with a deadline, which nothing before presentation makes                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHQ10           | partial    | R2a             | `RetireQueueT`, `Release`; `rhi.retire.model`, `rhi.retire.afterLoss` (a loss once observed refuses every later retirement, and queues nothing), `rhi.retire.collect.failedQuery`, `rhi.retire.retire.allOrNone`, `rhi.retire.Release.mustNotCallItsQueue`, `rhi.vulkan.retire.device.discrete` (two real timelines), `rhi.vulkan.retire.failedQueryThenLoss`, `rhi.vulkan.retire.fibers.oneCallAtATime`, `rhi.vulkan.retire.fibers.suspendingCompletionAsserts`. Missing: the debug mode's report of a release that calls its queue, which the queue refuses, and a texture with its slots (RHM10)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHQ11, RHQ13    | partial    | R2a             | `RetireQueueT`; `rhi.vulkan.outcome.matrix` (each outcome under a cancellation made while the call is in progress, and the join after it), `rhi.vulkan.retire.device.lavapipe`. The join's latency was measured on a prototype only ([P6](../../research/rhi/experiments/p6-present/README.md#join-on-cancel))                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHQ12           | verified   | R2a             | `releaseAfterDrain`; `rhi.vulkan.retire.failedQueryThenLoss` (drained and quarantined), `rhi.vulkan.retire.twoQueuesAfterTheDrain`, `rhi.vulkan.outcome.matrix`; injected loss only                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHQ14           | partial    | R2a             | `settle`, `judge`; on `ModelPlatform`, exhaustive and complete at a preemption bound above the scenario's steps: `rhi.observation.model.handshake`, `rhi.observation.model.handshake.outcomes`, `rhi.observation.model.rejectedReading`, whose mutants fail at the same bound; on a driver: `rhi.vulkan.outcome.matrix` (six native results, four places of a loss, with and without a cancellation), `rhi.vulkan.outcome.uncertainIsCommitted` (an uncertain point is published), `rhi.vulkan.outcome.handedBeforeTheCall`, `rhi.vulkan.outcome.observedInProgress`, `rhi.vulkan.outcome.rejectedReading`, `rhi.vulkan.outcome.contradictedWait`, `rhi.vulkan.outcome.rejectedServesAgain`. Missing: a present fence's reset (R5) and Metal's later feedback (R7)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHQ15           | partial    | R2a             | `quarantineDevice`; `rhi.vulkan.queue.quarantine`, `rhi.vulkan.inUse.quarantineConcurrently`, `rhi.vulkan.queue.loss.destroyUndrained`, `rhi.vulkan.retire.twoQueuesAfterTheDrain`. Missing: a presenter's cleanup that quarantines its device                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHQ16           | partial    | R2a, R2b        | `Uses`, `countIn`, `naming`; `rhi.host.Uses.drain`; `rhi.vulkan.inUse.countedBeforeTheMark` (a call is counted before it reads the mark, so a loss and a destruction between the two wait for it); a call held inside, against the destruction of each object it names: `rhi.vulkan.inUse.submit` (the completion's timeline, each of two waited ones, the pool of each of two buffers), `rhi.vulkan.inUse.recording` (every recording call that names objects, and each object, a render pass's nine attachments apart), `rhi.vulkan.inUse.descriptors` (writes and copies, either heap), `rhi.vulkan.inUse.readTimestamp`, `rhi.vulkan.inUse.timeline.queryTimeline`, `rhi.vulkan.queue.loss.endsAWait`, `rhi.vulkan.queue.loss.pausedWaiter` (and against a failed drain and quarantine), `rhi.vulkan.inUse.textureHeap.createTexture`, `rhi.vulkan.inUse.texture.createRenderView`; `rhi.vulkan.outcome.destroyWaitsForTheSubmit`, `rhi.vulkan.outcome.lossBeforeReservation`. Missing: presenters, and native callbacks, which the Vulkan backend has none of                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHW1            | partial    | T7, T13         | `Presenter`: one window per run on X11 and Wayland; several windows, a lost surface, and AppKit, Android and Win32 surfaces never ran; the system Mesa 25.2.6 exposes only the EXT forms of swapchain and surface maintenance, with the swapchain maintenance feature available, and Mesa 26.2.5 both pairs, either of which RHW1 accepts (RHI-D45); no Vulkan prototype refuses a second presenter for a window that still has one; on Metal P9's `Presenter` does, by the layer's device, with no record of detached presenters or of the residency-set limit; oracles 23 (P1) and 33                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHW2–RHW7       | partial    | T7, T8, T13     | `Presenter`, `AcquireResult`, `waitPresented`, `submitExtended`; on Vulkan, on Xvfb, Weston and headless Weston; on Metal, P9's `Presenter` and its `Helper` keep the lease, the timeout, stale and late answers, loss and parking, on a locked session, and its frames attach a lease's texture with no `initializeTexture`, as RHI-D137 has it, but pause before no retry of a `nil`, look at no point before one (RHI-D133), set the size during a request (RHI-D121), lease a texture without looking at its last submission (RHI-D123) and never had a reattachment fail or a late answer meet quarantine (RHI-D141; oracle 33). In the Vulkan prototype: no lease or acquisition serial; an acquire takes no timeout, runs no cleanup and never refuses for want of a spare image; after a loss the presenter is recreated, not reattached, and parks nothing (RHW7); no prototype refuses a call off the owner thread, or one whose borrow the program did not make ready, which P6's presenter takes itself (RHI-D162), keeps a lease across its generation's retirement (RHI-D114), creates an unclipped swapchain (RHI-D156), cuts a wait into slices that end for a loss (RHI-D159), reads the present mode's image count, creates its swapchain with that mode alone, counts a wait for queue zero's lock against the acquire's timeout by a deadline (`lockUntil`, RHI-D89), cuts a slice for a lock to the clock's range (RHI-D164), compares the timeout with the room left on the clock or saturates a native wait's nanoseconds, the cleanup's and the native acquire's (RHI-D99), pins its caller so that a presenter admits one call at a time (RHI-D90), reserves a present queue or reserves its destruction's cleanup, no destruction reports whether it parked, and no reattachment releases the old state before creating the new (RHI-D37, RHI-D40, RHI-D41, RHI-D43, RHI-D47, RHI-D53, RHI-D61); no timing leg records the present's entry and exit or runs a wrong-lock mock (RHI-D76); oracles 10 and 23 (P1)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            |
| RHW8            | partial    | T7, T13         | `PresenterDesc` takes the mode at creation; a mode the surface lacks falls back instead of failing; P9's has no mailbox to ask for and checks no drawable count; oracles 22 and 33                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHW9            | unverified | T7, T13         | `Presenter` reports a failure to borrow the display after the submission was accepted as a failed present, and marks a present pending whatever it returned but loss, so a failed present can leave its fence unsignalled; oracle 23 (P1); it resets the present fence after the work was accepted and ignores the result (RHI-D110), and retries no cleanup step; no fence signalled after an injected loss has been seen returning its image (RHI-D81), and no prototype keeps the native release waiting for RHW5's observations once a loss signalled the fence; on Metal P9's `exits` and `losses` runs take every exit but the rejected submission, and its `submitExtended` signals the completion event before the drawable (RHI-D122); no prototype's destruction discards held leases on a live device (RHI-D117), lifts a recording's hold on an ended lease's handles (RHI-D130), ends such a recording without the native call (RHI-D138, RHI-D145) or reserves for the images a driver made (RHI-D131), nor recovers from a failed creation that named the old swapchain (RHI-D139), nor takes a cleanup's steps in a set order (RHI-D184, RHI-D213, RHI-D216), nor makes a set of semaphores and fence when none is free, for which the prototype waits (RHI-D217), nor tells a busy window from a lost device (RHI-D185), nor checks a rebuild's surface again (RHI-D186), nor refuses a lease that has ended (RHI-D187), nor reads the loss mark between a cleanup's steps or at the end of a creation (RHI-D192) or between the releases of two generations (RHI-D200) or after the last of them (RHI-D204), nor reads the surface's extent in each acquire (RHI-D205), nor parks the claim on a window whose native objects are gone (RHI-D210), nor reads the loss mark last with every needed lock held (RHI-D161), or after a wait for one that a loss ended (RHI-D163); oracles 10, 23 (F1, P1) and 33                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHB1–RHB2       | verified   | R2a, R2b        | `planFamilies`, `effectiveScope`; `rhi.vulkan.device.attachmentLimits` (a device that draws into fewer than 8,192 texels a side is passed over, with the reason), `rhi.vulkan.device.optional` and `rhi.vulkan.pipelines.refusals` (each optional feature absent), `rhi.vulkan.device.enabledFeatures` (what is enabled against this clause's list, both ways), `rhi.vulkan.device.refusal.namesEachRequirement`, `rhi.vulkan.convert.everyStageAndAccess` (`transfer` is every transfer stage, and each other stage and access kind its own bits), `rhi.vulkan.convert.stagesOf`, `rhi.vulkan.seam.capturedSubmit` (the stage masks of a submission's semaphores), `rhi.vulkan.memory.sharing`, `rhi.vulkan.queue.copies.discrete` (copies by address), `rhi.vulkan.passes.arguments` (the pushed root, indices and indirect arguments by address), `rhi.vulkan.descriptors.heaps.discrete` (descriptor heaps), `rhi.vulkan.ported.commandAddresses.discrete`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHB18           | partial    | R2a             | `recordHanded`, `judge`, `FencedPlatform`; `rhi.observation.model.bound` (every order the library's own fences leave open; without either fence, or with the bound loaded first, a healthy device is lost); on a driver: `rhi.vulkan.outcome.handedBeforeTheCall`, `rhi.vulkan.queue.observe.idleAsksEveryTimeline`, `rhi.vulkan.queue.observe.contradictions`, `rhi.vulkan.queue.observe.allOnes`, `rhi.vulkan.queue.observe.memoryFailure`. `rhi.litmus.bound.native` and `rhi.litmus.bound.mutants` run optimized: on an Apple M4 Max under macOS each of 20 searches loses a device with every ordering weakened and without the reader's fence, and both fences lose none in several hundred times the reads such a search takes (2027-01-02); on x86-64, the control, nothing is lost. Missing: an Arm host in CI (RHI-D87)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RHB3–RHB9       | partial    | T3, T5, T12     | `usesHeapEmulation`, `heapEmulationCounts`; the emulated path also passes on RADV and lavapipe (T12); the path is chosen by build configuration and environment, not by device creation against RHB16's predicates; the Vulkan backend masks the task and mesh stages out of each native barrier when the device lacks mesh shading (`backend.d`), which lowers RHB8's effective stages, an empty side as no stage, but keeps the access kinds of a dropped stage and masks no stage the command pool's queue lacks (RHI-D78); P3's `Tracker` applies the named masks instead (RHI-D74); oracle 18                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHB10–RHB13     | partial    | T2, T5          | The Metal backend; P1's tests on Metal, except the timestamp entry the driver leaves unwritten. RHB12 now covers every pair of stages and earlier submissions to a queue, and the hazard corpus never ran on Metal, so whether its queue barriers order against an earlier submission is unverified (RHI-D68); P1's Metal backend emits one native barrier per call and closes no chain, which Apple's barriers do not form through a shared stage without work in it (RHI-D69); RHB12's recipe, the first barrier of each command buffer taking every stage on both sides with full device visibility, rests on Apple's text and a CPU model only (RHI-D77), and so do its narrower widening, later barriers skipping the first (RHI-D84), and the first barrier's host destination, which may need nothing native on Metal; oracles 18 and 25                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHB20           | unverified | T2, T13         | P1's Metal backend makes as many queues as it is asked for and lowers a wait to a native event wait (`waitForEvent`), and commits suspended segments in one array with whatever surrounds them (RHI-D140); oracles 8 and 18                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHB21           | unverified | —               | P1's Metal backend gives the load and store actions as they are, whatever the render area; oracle 32                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHB19           | unverified | —               | P1's Metal backend has no blit and no copy between textures (RHI-D105), so none through the depth of a 3D texture (RHI-D262), and passes a row pitch to the native copy as given, above its limit too (RHI-D106); oracles 30 and 32                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHB14           | partial    | T2, T3          | The Metal and `-di` configurations of [P1's recipe](../../research/rhi/experiments/p1-nga-port/dub.sdl); Metal is the default without a presenter that has passed a visible run (RHI-D125, RHI-D134); oracle 18                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHB15           | partial    | T4, T5          | The prototypes: within tolerance on RADV, lavapipe, Metal and KK but for text-lab's loupe (no blit). On the heap path `sparkles:rhi` replays every recorded frame, the loupe among them, as the reference canvas draws it: no texel differs on the RX 9070 XT or on lavapipe, and the tests ask for that there, leaving the clause's tolerance to other drivers (`rhi_oracle.replay.radeon`, `rhi_oracle.replay.lvp`, `rhi_oracle.compare`). It runs the corpus as RHS1's row says. Missing: the other paths                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| RHB17           | partial    | T8, T13, R2b    | On the heap path: `rhi.vulkan.queue.loss.discrete`, `rhi.vulkan.queue.loss.destroyOrder` and `rhi.vulkan.inUse.recording`, which treat `vkDeviceWaitIdle`'s return after an injected loss as the drain and release what was destroyed only then. On Metal P1's `waitIdle` now waits for the completion event and every commit's feedback, which covers no drawable signal, and signals an empty join's events outside any commit; no prototype has a queue wait for an acquisition left unconsumed by a loss before it drains (RHI-D170); oracles 8 and 33                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHB16           | partial    | T12             | `inspectEmulationCandidate` checks most of the emulated path's predicates, `descriptorBindingUpdateUnusedWhilePending` included, on the path the build selects; device creation does not select between the paths; oracles 16 and 30                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHV1, RHV4      | unverified | —               | [P3's recommendation](../../research/rhi/experiments/p3-sync/README.md#the-validation-question); nothing tracks a `submit` in progress (RHI-D128), an ended lease (RHI-D130, RHI-D151) or a lease that starts initialized (RHI-D137); oracles 9, 15, 23 (P1) and 33                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHV2–RHV3       | partial    | T6              | `Tracker` in [`tracker.d`](../../research/rhi/experiments/p3-sync/src/tracker.d); accesses declared by the harness, not by pipelines, with no stage or slot kind (RHI-D35); oracle 19. Its replay is not RHV3's: a wait by an unrelated queue clears a hazard for every queue, a first read of an uninitialized texture goes unreported, and two heaps' textures at one offset collide (oracle 25); no pipeline declares its root's own byte ranges (RHI-D59); the replay records a submission's effects after it, never before the native call, and keeps every entry (RHI-D72, RHV3); it has no notion of a destroyed texture or heap (RHI-D107), nor of a submission whose outcome is not known yet (RHI-D142)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RHV5            | partial    | T6              | `Tracker`: 25 of 25 broken variants, none of the correct ones; no variant records the kind of report it is owed, and the tracker counts `noinit` like the hazards (RHI-D108); P3 ran its broken variants on the drivers, which RHV5 now forbids (RHI-D127); no programmer-error corpus                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RHV6            | partial    | T1–T5           | Clean on RADV, lavapipe and KK under the layers, and on Metal under API and shader validation ([`validation-d-tests.txt`](../../research/rhi/experiments/p4-metal/results/validation-d-tests.txt), [`validation-painter.txt`](../../research/rhi/experiments/p4-metal/results/validation-painter.txt)); GPU-assisted validation does not compile on MVK; oracle 20. In `sparkles:rhi` a message of either layer fails the test it comes in, by the fixture each driver test opens its device with                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RHV7            | verified   | T6              | `usesClassicCommands`; P3's twin runs; oracle 21                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHV8–RHV9       | unverified | —               | `Tracker` reports one kind of hazard and has no host-access announcements; oracles 19 and 25                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| RAL1–RAL2       | verified   | R1              | `Extent`, `isRangeAllocator`, `optionalPrimitives`. R1 is the suite of `sparkles:range-alloc`: 140 tests with LDC and with DMD, in debug, in an optimized build with assertions live and under AddressSanitizer, 2027-01-02; `extent.basics`, `extent.concept`, `combinators.segregator.unitMismatchRejected`, `matrix.buildingBlocksAndCompositions`, `compose.everyPairTwoDeep`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RAL3            | verified   | R1              | `hasPrimitive`, `hasPrimitiveIn`; `extent.capabilityTraits.signatureMismatch`, `extent.capabilityTraits.exactTypes`, `extent.capabilityTraits.introspected`, `extent.capabilityTraits.templatesAndReceivers`, `extent.capabilityTraits.privateOverloadsDoNotCount`, `matrix.combinators.onePrimitiveAtATime`, `matrix.malformedPrimitivesThroughEveryCombinator`, `matrix.compositionOrder`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RAL4–RAL5       | partial    | R1              | `HostArray`, `MaskedArray`; `safety.tupleofReachesNoBook`, `safety.sequencesThatDoNotCompile`, `safety.trustedMembersRestOnSystemFields`, `safety.booksStayWithTheirHost`, `safety.onlyPlainValues`, `safety.buildingBlocksAndCombinatorsArePure`, `safety.aHostThatThrowsMidway`, `safety.noHostMemoryIsAFailure`, `bound.failedPlacementKeepsEarlierUndo`, `halts.everyWitness`, a host allocator that refuses each block of each constructor's books included. Missing: DMD 2.115 and LDC 1.43 let safe code write a system field through the tupleof of a call that returns by reference, which no declaration in the library can refuse (RAL4)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RAL6            | verified   | R1              | `tryRoundUp`, `granulesOf`; the model tests; `extent.checkedArithmetic`, `bump.expandNearUlongMax`, `bitmap.hugeRequestsNeverWrap`, `offsetHeap.hugeRequestsAndWideAlignments`, `tlsfHeap.hugeRequestsNeverWrap`, `tlsfHeap.alignedPaddingPast32Bits`, `combinators.segregator.expandNearUlongMax`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RAL7            | verified   | R1              | `BumpRange`; `model.bumpRange`, `bump.paddingReturnsWithTheLastAllocation`, `bump.aReturnedExtentIsNeverTheLastAgain`, `bump.onlyTheLastExtentGrows`, `ownership.bumpPaddingIsNoExtent`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RAL8–RAL9       | verified   | R1              | `BitmapBlocks`, `OffsetHeap`; `model.bitmapBlocks.heap`, `model.bitmapBlocks.slots`, `model.offsetHeap.bytes`, `offsetHeap.alignedAllocateIsComplete`, `offsetHeap.capFailsAlignedRequests`, `bitmap.doubleFreesAreRefused`, `equivalence.bitmapBlocksVsPhobosBitmappedBlock`; `OffsetHeap` places as the C++ allocator on the four recorded traces, 2.5 million operations (`traces_test.d`)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RAL10           | verified   | R1              | `Retiring`, `RetirementMark`, `PointMap`; the models with last-use points (oracle 5), `retiringModel.bitmapBlocks`, `retiringModel.offsetHeap`, `retiringModel.tlsfHeap.granules`, `retiringModel.allocatorList`, `retiringModel.combinators`; `retiring.everyAllocationCollectsFirst`, `retiring.aParentThatRefuses`, `retiring.aParentThatRefusesAtOnce`, `retiring.aParentThatThrows`, `equivalence.retiringAtReachedPointsIsTheParent`, `retiring.aListOfUnequalGranules`; oracle 28: `ownership.retiredAgainAfterCollection`, `ownership.bulkResetWhileOutstanding`, `ownership.outstandingAtEveryParent`, `ownership.refusedResetChangesNothing`, `ownership.refusedByTheCompiler`, `ownership.claimsFollowValues`, `ownership.cyclesEnd`, `ownership.lastUse.freedWithoutARetirement`, `ownership.lastUse.olderThanTheUse`, `ownership.lastUse.aSpaceMadeAgainOnOtherBytes`, `ownership.lastUse.bytesAnotherListUsedBetween`, and `halts.everyWitness` for the second retiring allocator refused. The hazards are judged by comparing points, on no GPU                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RAL11           | verified   | R1              | `Bound`; `bound.texturesByRequirements`, `bound.exhaustedParentPlacesNothing`, `bound.failedPlacementAcquiresNothing`, `bound.failedPlacementKeepsEarlierUndo`, `bound.onlyAParentWithoutIndirectionsIsCopied`, `ownership.rollback.aTopBehindAPointer`, `safety.aPlacementThatThrows`, `allocatorList.objectsGoBeforeTheirHeap`, `compose.boundOverAListOfUnequalAlignments`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RAL12–RAL13     | verified   | R1              | `AllocatorList`, `FrameRing`; `model.allocatorList`, `allocatorList.strideAndAlignment`, `allocatorList.spacesStayInTheirStride`, `allocatorList.capOnSpaces`, `allocatorList.objectsGoBeforeTheirHeap`, `allocatorList.whatDropsAPendingSpace`, `ownership.pooledListUnderRetirement`, `ownership.refusedByTheCompiler`, `frameRing.reusedAtTheirPoints`. What a factory gives a space made again is the program's (RHI-D86, RHI-D88)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RAL14           | verified   | R1              | `Segregator`, `StatsCollector`, `FallbackAllocator`; `model.segregator`, `model.fallback`, `model.statsCollector`, `combinators.statsCollector.counts`, `compose.statsOverAListOfUnequalGranules`, `ownership.segregatorWhoseRulesDisagree`, `combinators.routers.needSpace`, `ownership.refusedResetChangesNothing`, and `halts.everyWitness` for parents that overlap                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RAL15           | verified   | R1              | `TlsfHeap`, `MaskedView`; `model.tlsfHeap.bytes`, `model.tlsfHeap.paged`, `tlsfHeap.alignedAllocateIsComplete`, `tlsfHeap.maxAllocationsAndBookkeeping` (both formulas, a power-of-two cap), `tlsfHeap.limitOnGranulesAndAllocations` (the constructor's own check, `fits`, at the limit and one below it, by size alone), `tlsfHeap.paged.leafExhaustion`, `tlsfHeap.paged.foreignExtentInAnUnmadeLeaf`, `ownership.freedAgainInsideAMergedRange`, `equivalence.tlsfHeapPlacesAsOffsetHeap`; the dense and the paged heap place as the C++ allocator on the four recorded traces (`traces_test.d`), and the dense books measure exactly the formula's bytes on each ([`ral16.txt`](../../../libs/range-alloc/bench/results/ral16.txt))                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RAL16           | verified   | R1              | [`ral16.txt`](../../../libs/range-alloc/bench/results/ral16.txt), five runs in a row with the double-free detection on, each of 15 processes of 7 replays (RHI-D165), judged by `failure` and `verdict` (`range_alloc_bench.verdict`): in every process 0.874, 0.872, 0.877 and 0.821 times the C++ allocator's net instructions on textures, roots, slots and mixed, with the same failures and placements; and net time at the median over each run's processes 0.90–0.93, 0.95–0.96, 0.71–0.74 and 0.93–0.94 times. On one machine, at a load of 2 to 3; of the 75 processes, 7 exceed 1.0 on some trace                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RAL17           | verified   | R1              | `isLive` of `BitmapBlocks`, `OffsetHeap` and `TlsfHeap`; `bitmap.doubleFreesAreRefused`, `ownership.freedAgainInsideAMergedRange`, `ownership.retiredAgainAfterCollection`, `tlsfHeap.paged.foreignExtentInAnUnmadeLeaf`, `combinators.routers.needSpace`, and `halts.everyWitness` for parents that overlap; oracle 28                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RAL18           | verified   | R1              | `BusyMark`; `halts.everyWitness` runs each hook that calls back, through its own composition, a parent or a sibling, in a process of its own, and each allocation, free, reset and query of each building block, made directly while its mark is set; `halts.notOnUnrelatedAllocators`, `compose.parentsByReference`, `bound.failedPlacementKeepsEarlierUndo`; oracle 28                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |

## 5. Limits of the evidence

- **Prototypes are not the library.** Every `verified` row says that the
  model can meet the obligation; the library must meet it again under its
  own tests.
- **One discrete GPU.** All hardware results come from one RDNA 4 card,
  which forgives weakened barriers and keeps compression metadata coherent.
  The aliasing and layout rules need a GPU that does neither, and so do
  the waits and barriers of RHS5: RADV and lavapipe are coherent, so an
  omitted wait or barrier there may still read the written values, and a
  non-coherent GPU must run the corpus, L2 and L3 before production use.
- **No GPU driver on an Arm host.** RHB18's fences rest on a CPU litmus
  test on an Apple M4 Max, under macOS and aarch64 Linux, which models the
  driver's counter read as a plain load; no Vulkan driver on an Arm host
  ran the real race, and none was seen reading its counter without a
  barrier. The writer's gap, a record and a native call reordered, was
  never observed, on either system. The bound's litmus test (oracle 23,
  F1) must run on an Arm host
  in CI before production use (RHI-D87).
- **The interleaving model's verdict is only for its bound.** An
  exhaustive search of `sparkles.base.sync`'s explorer that completes has
  run, up to the order of independent operations, every schedule with at
  most its stated number of preemptions, and its verdict holds for that
  bound and no other
  ([oracle 1](../base/sync/testing.md#oracle-1-the-interleaving-model)).
  That rests on bounded partial-order reduction
  ([DS31](../base/sync/decisions.md#ds31-bounded-partial-order-reduction)),
  whose implementation is tested against plain enumeration, not proved:
  `sync.model.DPOR.matchesBoundedEnumeration` compares it with plain
  enumeration of the bounded schedules at bounds 0 to 3, over
  sequentially consistent loads and stores in programs of three threads,
  six or seven steps and two locations. Those programs have no
  read-modify-writes, weak-memory loads, fibers or spurious wakeups. A
  mutant's failure is an order the explorer found and needs no complete
  search; the scenarios that must hold need one. F1 runs them
  exhaustively and to completion at a bound no less than the scenario's
  length (RHI-D91, RHI-D100, RHI-D101). There the bound cuts nothing,
  which removes only the bound's interaction with the reduction. Their
  verdicts still rest on the reduction being right for whatever the
  scenarios use outside the comparison's scope. As the sixteenth
  independent round modelled them (`f1_model.d`), the handshake uses a
  compare-and-swap, and the bound uses a relaxed store and load of the
  GPU's counter, a step that runs only if a load saw the submit, and
  three locations; no probe modelled the maximum's scenario. Neither
  DS31's comparison nor the seventeenth round's measurement covers these.
  Extending that comparison, or an exhaustive strategy without the
  reduction for F1 to check against, is a follow-up for
  `sparkles.base.sync` (RHI-D101). Before DS31, the seventeenth
  independent round measured the explorer at bound 2 missing an outcome
  that plain enumeration at bound 2 finds in 293 of 400 random programs
  of three threads (`explorer_diff.d`).
- **Fibers were modelled.** The pinning of RHI-D90 rests on a probe with
  the real `Mutex`, a minimal fiber parker and a model of the presenter;
  the seventeenth independent round repeated it, and RHI-D97's case of a
  collection, on `sparkles:event-horizon`'s scheduler, the presenter and
  the retire queue still models; no run drove a real presenter or retire
  queue from fibers.
- **Window systems' borrows were read, not run.** The owner-thread rule of
  RHW6 comes from `sparkles:wsi`'s backends, and so does which of them lends
  its connection: only Wayland's does, and RHW6 asks for a borrow on AppKit by
  its own choice. No run had two connections, and no two-window run drove a
  compositor session.
  RADV's graphics family and lavapipe expose one queue each, so the
  reserved present queue of RHW6 cannot be exercised on the project's
  hardware; only its absence is.
- **No Metal frame was seen.** Every run of P9 was made on a Mac whose screen
  was locked and its lid closed. Windows were made and drawables presented,
  but no window was visible, every `presentedTime` was 0, `nextDrawable`
  never returned `nil`, the layer handed out 8 drawables with a maximum of 3,
  and FIFO could not be told from immediate. Of the display asleep, only
  holding, presenting and the order of events were recorded, not when a
  presented drawable's texture comes back. No submission was rejected, no
  request waited a second and no window was closed during a loss. The visible
  run of oracle 33 is to fill what a session can (RHI-D125).
- **No Metal wait was seen to expire.** That one can, and that the work behind it
  then runs, is Apple's text (RHI-D132); its length is unstated, and P1's
  Metal backend, which lowers a wait to an event wait, reported none. The
  barrier that replaces it never ran. Whether a drawable's wait can expire is
  unstated too, and would show as a frame drawn while the display still reads
  its texture. How MoltenVK and KosmicKrisp, which the Vulkan backend runs on
  until Metal is the default, wait on a timeline was not looked at.
- **No real GPU hang.** Device loss was injected. What a hang does to memory
  and to the window system is untested.
- **The prototypes are not the contract's implementation.** An
  independent review of the prototypes found that the emulated path counts
  a view's references outside its lock, that P3's tracker drops hazards a
  third queue's wait does not order, and that a fallback allocator over
  overlapping parents hands out one extent twice. The revised requirements
  (RHD5, RHV3, RAL17) forbid each; oracles 24, 25 and 28 must catch them.
- **Concurrency in the prototypes is untested.** The Vulkan backend counts
  submissions in a plain field from every queue's thread, and its address
  maps publish records guarded only by sequence counters; RHG3 and RHQ5
  forbid what that allows, and oracle 12's concurrency probes must check it.
- **Corpus counts are per run, not per device.** The tracker's 25 of 25
  holds for the variants that ran; on lavapipe the cross-queue scenarios
  did not, for want of a compute-only queue.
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
