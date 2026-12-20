---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-19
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
   and the debug mode. Each run records, per driver and scenario, whether
   the scenario ran, was skipped or cannot run there: lavapipe has no
   compute-only queue, so its cross-queue scenarios are skipped. The correct
   variants and their setup follow the rules as revised: an initialization is
   followed by the barrier any transfer write needs, conflicting submissions
   are ordered by a wait or by an observation of the earlier one (RHQ4), and
   an alias scenario creates its textures again in every iteration (RHM8,
   RHM9). P3's scenarios and harness, and P1's texture-upload tests, are
   migrated to those rules before the corpus gates a slice; setup and two
   consecutive alias iterations then run under the debug mode without
   clearing its history, the corrected variants are clean (RHV5), and
   deleting each edge in turn reports the pair it ordered. Covers RHS,
   RHV3, RHV5.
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
   that must report it. Covers RHQ5–RHQ9, RHQ12 and RHQ15: a `waitIdle` made to fail repeatedly
   must release nothing, and one that never succeeds must leave the device
   quarantined. Destroying between the loss and the drain must release no
   native object until the drain, then each once, children first (RHQ8). A heap, a texture placed in it and a view of the texture are destroyed in each of the six orders, with the drain in each gap and with and without a delayed callback: every order that destroys a parent before its child is reported (RHG4, RHV4), and every other one releases the view, the texture and the heap once each, in that order; under quarantine nothing native is released. A device destroyed after its drain with a child still alive is reported. A drain that keeps failing, with releases held by a retire queue: `quarantineDevice` runs each held release once, releasing no native object, the children and then the device are destroyed in order, and a later `waitIdle` that the driver would let succeed establishes no drain (RHQ12, RHQ15). Host quiescence (RHQ16): a waiter
   paused after the driver returns, and a native callback paused before it
   publishes its status, are each raced against a destroy, a failed drain
   and quarantine; no released host state may be touched, and each admitted
   wait must return exactly once. On a model of the Metal backend, the feedback of
   every commit is delivered while an empty join's event wait is still
   blocked: the drain must not be established until the queue's completion
   event passes the join (RHB17). It cannot show what
   a real GPU hang does, nor that a driver's drain is complete.
9. **The programmer-error corpus** (planned). One program per error RHV4
   lists, each with a correct twin differing only in that error. The debug
   mode must flag the error once and the twin never. Covers RHV4, RHC4,
   RHM4 and RHS2.
10. **Fault injection** (planned). A backend hook makes the next native
    object creation fail: a view or sampler for a descriptor write, a heap
    past the live-heap limit, a depth-stencil state at its creation. The
    caller must see the failure value and unchanged state. Failures inside a
    recording poison it (RHC11), and failures at each step of a submission
    give the outcome RHQ14 names. Each exit of RHW9's table is injected,
    a repeated cleanup failure and a failed fence reset included, with the signal cycles, waits,
    releases and fence arms counted: progress resumes or the presenter is
    quarantined. A failed reset rejects the submission with the lease held; a
    cleanup failure followed by a paused acquire makes no native call, and
    the next acquire that returns a lease retries only the failed step; a
    presenter destroyed with a cleanup still failing hands it to the device;
    no semaphore is waited for twice and no unarmed fence is waited for. Covers RHG1, RHD3, RHM5, RHP7, RHC11, RHQ14 and RHW9.
11. **Binary mismatch** (planned). PSO creation from a binary of each other
    path, from a truncated binary, and with a stated workgroup size that
    differs from the module's: a binary of another container, a truncated one,
    and a module declaring the other Vulkan path's capabilities must fail
    with a value (RHP1); a workgroup size the binary records must be
    rejected when stated otherwise (RHP4); nothing may crash. A Metal workgroup mismatch, which the
    binary does not record, is out of reach. Covers RHP1 and RHP4.
12. **Callback and concurrency probes** (planned). A diagnostic callback that
    records its thread and attempts to re-enter the library under a debug
    check (RHG2). Recording from one pool per thread while other threads
    create and destroy objects, under ThreadSanitizer and the validation
    layer's thread checks (RHG3). Two queues submitting at once with one
    injected failure on the Nth submission, which must fail exactly once; a
    loss injected while another thread waits without a timeout, which must
    return `deviceLost` (RHQ5); heaps created and destroyed while another
    thread resolves ranges of an unrelated live heap.
13. **Pipeline state scenes** (planned). A strip and a list drawing the same
    quads to identical pixels; a blend-constant erase against a two-PSO
    reference; depth and stencil states switched per draw against the same
    states as separate PSOs. Covers RHP5–RHP7.
14. **Retire-queue scripts.** Timelines advanced by hand through fake
    queries: releases run at, and only at, their points, in the order
    RHQ10 states, and a join runs exactly the releases due. A query that
    fails, with `deviceLost` or another error, on one timeline must leave
    no release that already ran on another in the queue. The same scripts
    on a real device, and on an injected-lost one, check RHQ12. A retire
    call that queues a texture and its slot together, against a queue with
    room for one, must queue neither. Covers RHQ10–RHQ13. Planned, but for the fake-timeline scripts, which T8 runs.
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

23. **Trace models** (planned). Small programs, each with a correct twin,
    run first through a CPU model of events and permitted outcomes that
    enumerates their schedules, failure edges included, and then on every
    path, with readback after an observation. Before any slice relies on a
    trace, two readers classify it independently and must agree on its
    legality, the owner of each release, the outcomes, the native cleanup
    and the expected coverage. Every trace has one eligibility record,
    the same for the slices and the oracles: the model's result, the native
    result on each driver, or why a driver cannot run it (lavapipe has one
    queue); a multi-queue trace passes natively on at least one driver with
    two queues (RADV) and through the model elsewhere. A correct twin is
    clean in RHV5's sense, expected incomplete coverage included:
    - **S1:** write X, barrier compute to compute, read X; remove each access
      scope in turn; repeat as read then write with empty access kinds, and
      as two writes. Write–read and write–write need visibility, read–write
      only execution order (RHS1).
    - **S2:** a dispatch writes a root, indices and indirect arguments, a
      barrier makes them visible to the shader, index and indirect stages,
      and a draw consumes them; omit each destination in turn (RHS1, RHC6).
    - **S3:** A writes X; B waits for A; C waits for B and reads X. Remove C's
      wait, and add an unrelated D that waits for A: the chain passes, both
      broken cases fail, and D's wait changes nothing. On one queue, B1 writes X
      and signals (T, 3), B2 signals (T, 5) without waiting, and C waits for
      (T, 5) and reads X: that is ordered (RHS5, RHQ4).
    - **S4:** record the reader first on another thread, then submit writer,
      barrier and reader; narrow the barrier's destination to the vertex
      stage while a fragment shader reads (RHQ2, RHS1).
    - **S5:** two workgroups of 64 lanes take output elements by a 32-bit
      atomic fetch-add, and the results must be a permutation of 0–127.
      Plain and mixed increments of one word, and a relaxed flag publishing
      a payload, are classified illegal by the model and never executed
      (RHP12, commands section 2).
    - **L1:** one of two readers delayed, a third recording discarded, a
      texture and its copied slot retired together, then the offset and the
      slot reused: the latest use wins, and no old incarnation samples new
      data (RHG7, RHQ10, RHM10). L1 needs the retiring slot allocator and
      runs from R4.
    - **L2:** a late read of an old texture on another queue, then a new
      texture initialized over part of its placement; vary the offset, the
      heap and the wait (RHM8, RHM9); in one variant the CPU
      observes the old texture's point before the new initialization is
      submitted, which is legal (RHQ4).
    - **L3:** a submission writes X and signals (T, 1); the CPU observes it,
      returns X's range to an arena, destroys T, allocates Y over the same
      bytes, and another queue writes Y: legal, and with the observation
      removed, a hazard (RHQ4, RHI-D18). A draw reads slot S naming A; S is
      rewritten to B before the submission and A destroyed: legal, and
      destroying B instead is an error (RHC2, RHI-D19). An unchanged live
      range written by two submissions with neither a wait nor an
      observation before the second call's entry is a hazard, and a
      pointer the GPU wrote and a later draw follows is incomplete coverage.
      The observation is injected before the second `submit` begins, while
      it is in progress but not yet accepted, and after it is accepted: clean,
      hazard and hazard (RHQ4, RHV3). Each is repeated with a query, a
      successful wait, a timeout, a point of an unrelated timeline and a
      rejected attempt in place of the observation: a query or a successful
      wait gives the same results, while a timeout, a point of an unrelated
      timeline or a rejected attempt orders nothing, a hazard in all three
      positions. The debug mode's replay, delayed until after the
      observation, gives the same results. A read of X's earlier
      value after the observation is checked as well as the overwrite.
    - **F1:** inject each failure of a submission — before reservation, in
      the driver's submit, after acceptance, in later feedback — and of a
      present — acquire, submit, fence reset, display borrow, present —
      each also raced with a cancellation; the outcome, the pending uses,
      the fence states and the native destructions must match the model
      (RHQ14, RHQ11, RHW9). A loss observed on another queue while a `submit`
      is paused before its reservation, the reservation then failing, gives
      rejected and no consumed point; paused after entering the native call,
      accepted or uncertain as the driver reports; paused past its
      reservations but before the native call, uncertain; a published outcome never changes (RHQ16). The submission half runs from R2, the present
      half from R5.
    - **F2:** a release that calls its retire queue under the debug mode; a
      collection whose second timeline's query fails, then a loss (RHQ10,
      RHQ12).
    - **P1:** two windows on one device, an independent resize and pause, a
      repeated image index, a lost surface, a failed borrow and a rebuild:
      no stale lease, no unwaited semaphore, the other window survives, and
      a paused acquire makes no native call; the same image index
      reacquired gets a new serial, and a recorded use of the old lease is
      reported; a failed borrow followed by a pause leaves the cleanup
      outstanding until the next acquire that returns a lease (RHW2, RHW6,
      RHW7, RHW9).
24. **Concurrent descriptor copies** (planned). Several threads copy from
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
    and agree with an independent graph model on random traces (RHV3).
26. **Wire-schema goldens** (planned). One root and its nested structs in D,
    Slang and Metal, with arrays, matrices and triples: generated offsets
    and the shaders' reflection match golden bytes, and readback of a
    GPU-generated root matches the CPU's packing. Roots at a heap's base
    plus 4 and null after a valid root are checked against a CPU oracle
    before any GPU run. The compiled address arithmetic of each module, read
    from its disassembly, is checked against a CPU model at the indices
    `0x7fffffff`, `0x80000000` and `0xffffffff`, without dereferencing an
    invalid address: a portable module must compute the first exactly, and
    only a `largeIndices` module may use the others. A native run past 2^31
    runs only where the heap is that large, and requires the pointer plus
    the offset plus the access width to fit (RHP3, RHP11).
27. **Timeline order** (planned). A queue gated by a controllable event
    signals value 1 while another queue tries to signal 2 on the same
    timeline: the debug mode reports it at the second submission. Values that
    do not increase, values one past `maxTimelineStep` from the current
    value, from a value still pending or from a value still waited for, and waits for points no accepted
    submission signals and not yet reached are each reported; values
    exactly `maxTimelineStep` away and a wait for the initial value are not
    (RHQ3, RHV4). The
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
    paged tables (RAL10, RAL15, RAL17). The witnesses of the
    composition probe a review ran on 2026-12-19 run too, against a
    two-slot binding: a placement hook that allocates through its own
    binding, then fails or throws; a release hook that allocates through
    its own binding, through a sibling binding over the same parent, or
    from the parent directly; and a release hook of an allocator list's
    space that allocates through the list while that space empties: each must halt before anything changes, in
    both builds, run in a child process whose halt the test expects, while
    the same hooks calling an unrelated allocator are legal (RAL18).
29. **Allocation instrumentation** (planned). Allocation hooks on every
    domain — the host allocator, `malloc`, the backend's pools — count what
    recording, submission and presentation allocate, cold, warm and one
    past each reservation; the last must fail before committing (RHG8,
    RHC11).
30. **Profile conformance** (planned). One field of a resumed pass changed
    at a time (render area, load operation, clear value); a texture description whose memory
    requirements exclude the texture heap's memory; and each feature of
    RHB1 and RHB16 hidden in turn: each is refused or reported as the
    requirement says, never run. An indirect draw of count two, whose
    records the shader tells apart by first instance, runs on every path
    and draws both records (RHC5, RHC6, RHM7, RHB3, RHB16).
31. **Slot kinds and fixed inputs** (planned). A slot written as sampled,
    rewritten as storage with a texture that has both usages, its old
    texture destroyed, then sampled; the reverse direction; an overlapping
    copy; and a failed rewrite, which leaves the slot's previous kind and
    view for the next use of that kind: in the model each mismatched use is
    reported before dispatch, and a correct rewrite of the same kind reads
    the new texture on every path (RHD8, RHV4). A dispatch whose shader
    writes the first word of its own indirect arguments, a byte next to
    them, and the same write in a separate dispatch followed by a barrier:
    only the overlap is reported, in the model, and it is never executed
    (commands section 2, RHC6).

## 4. Evidence ledger

The runs are the T-numbers of [section 2](#_2-runs).

| Requirement     | Status     | Runs        | Evidence                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| --------------- | ---------- | ----------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| RHG1            | partial    | T1–T3       | Every backend function is `nothrow @nogc` and returns `GpuError`, but `assertSpirv` and the Metal archive check assert (RHP1), the 65th heap asserts in `BufferAddressMap` (RHM5), and `writeTextureDescriptor` returns nothing (RHD3)                                                                                                                                                                                                                                                                                                                                                                                                         |
| RHG2            | partial    | T1          | `setErrorCallback`; synchronous calls with stack buffers; no probe of re-entry or threads (oracle 12)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHG3            | partial    | T1          | `nga.renderContinuation.parallelSegmentsTimestampsPoolReuse` records from three threads under the layers' thread checks; no concurrent creation or destruction (oracle 12)                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHG4            | partial    | T1, T8      | The rule is stated in [`api.d`](../../research/rhi/experiments/p1-nga-port/src/nga/api.d); destruction after loss runs in T8; nothing detects a violation without the debug mode; the order of destruction on a lost device is not checked; oracle 8                                                                                                                                                                                                                                                                                                                                                                                           |
| RHG5            | unverified | —           | [P4's friction list](../../research/rhi/experiments/p4-metal/README.md#the-friction-list), row 17; the path is a query (`usesHeapEmulation`), not a capability field; oracle 16                                                                                                                                                                                                                                                                                                                                                                                                                                                                |
| RHG6            | partial    | T1, T12     | `createDevice`, `inspectCandidate`, `appendCapabilityDiagnostic`, `hideCapabilities`; `nga.deviceSelection.namesWhatIsMissing` names hidden extensions and features on both Vulkan paths (RADV, lavapipe). Metal names its one requirement, but no run failed creation there; oracle 16                                                                                                                                                                                                                                                                                                                                                        |
| RHG7            | unverified | —           | The prototypes free at one point per object; none tracks references held by recorded, unsubmitted command buffers or by waiters on a timeline; nor ends conflict history at an observation (RHI-D18), nor pins slot targets at acceptance (RHI-D19); oracle 23 (L1, L3)                                                                                                                                                                                                                                                                                                                                                                        |
| RHG8            | partial    | T1          | Recording and submission are `nothrow @nogc`; the Vulkan backend grows its submission scratch inside `submitExtended` with `growArray`, which RHG8 forbids past a reservation; oracle 29                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHM1            | partial    | T1–T3, T12  | `createGpuHeap`; every functional test addresses heaps from roots and commands (T1–T3); `nga.gpuHeap.cpuPointerByType` (a CPU pointer for `cpuVisible` and `readback`, none for `gpuOnly`) ran only on Vulkan, RADV and lavapipe, both paths (T1, T12); the failure path returns an empty heap by inspection                                                                                                                                                                                                                                                                                                                                   |
| RHM2            | partial    | T6          | The three types exist (`MemoryType`); readback is write-combined video memory on RADV ([P3's surprises](../../research/rhi/experiments/p3-sync/README.md#what-was-surprising))                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHM3            | partial    | T1–T3       | `destroyGpuHeap`, `nga.api.gpuRange.fromHeap`: copies alias by construction; nothing detects a violation without the debug mode (a second destroy)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| RHM4–RHM5       | unverified | —           | P4's friction list, rows 3–4; [P4a's bends](../../research/rhi/experiments/p4a-kosmickrisp/README.md#where-the-api-is-not-honoured), item 5; oracles 9 and 10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHM6            | verified   | T1–T3       | `createTextureHeap`: a heap of the size asked, with no CPU address in its type; `nga.textureCopy.pitchRoundTrips`                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHM7            | partial    | T1, T12     | `getTextureSizeAlign`, `createTexture`; Vulkan, both paths, RADV and lavapipe: `nga.textureHeap.placementOffsetsChecked` (aligned offsets succeed; misaligned, past-the-end and wrapping offsets return null; `textureHeapAlignment` a multiple). The Metal backend passes the offset to `newTextureWithDescriptor` unchecked; no test places a texture whose memory requirements exclude the heap's memory (oracle 30)                                                                                                                                                                                                                        |
| RHM8            | partial    | T1–T3       | `initializeTexture`, recorded before first use in every test and painter; nothing detects a violation without the debug mode. P3's harness and alias scenarios, and P1's texture uploads, follow no barrier after the initialization and reuse an aliased texture in the next iteration, so they must be migrated before they gate a slice (oracle 4)                                                                                                                                                                                                                                                                                          |
| RHM9            | partial    | T6          | The aliasing scenarios of [`scenarios.d`](../../research/rhi/experiments/p3-sync/src/scenarios.d) pass on RADV and lavapipe, but reuse a texture after another was initialized over it, which RHM9 now forbids (oracle 4); their broken variants never corrupted RDNA 4, so hardware cannot confirm the rule                                                                                                                                                                                                                                                                                                                                   |
| RHM10           | partial    | T4, T10     | `TexturePlacement`, `TimelineClock`, `Retiring`; the repeat runs on lavapipe and RADV; retiring a texture and its slot in one call that queues both or neither is not exercised (oracle 14)                                                                                                                                                                                                                                                                                                                                                                                                                                                    |
| RHD1–RHD2       | verified   | T1–T3, T12  | `createTextureDescriptorHeap`, `createSamplerDescriptorHeap`, `writeTextureDescriptor`, `copyTextureDescriptors`; `nga.shaderAbi.rootLayoutPointersDescriptorSlots` on RADV, lavapipe (both paths, T12), Metal and KK, and on MVK only with `NGA_EMULATION_IGNORE_LAYOUT_SUPPORT=1`: its 4,000-slot sampler heap is past MVK's reported 1,212-descriptor set                                                                                                                                                                                                                                                                                   |
| RHD3            | unverified | —           | P4a's bends, item 3: a failed write reaches only the callback; oracle 10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHD4            | partial    | T6          | The corpus scenario of a slot rewritten by the CPU; `Tracker` reports its broken variant; RADV and lavapipe only                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RHD5            | partial    | T1, T12     | `nga.shaderAbi.concurrentDisjointSlots`: four threads write and copy their own slots 2,000 times each, checked in the shader, under the layers, on the heap path and on the emulated path with its lock (RHB9), on RADV and lavapipe; Metal and the Mac's emulated drivers never ran it. No test copies from one source on several threads, and the emulated path changes a view's reference count outside its lock (`copyEmulatedTextureDescriptors`, `releaseView`), a race the library must not repeat (oracle 24)                                                                                                                          |
| RHD6            | partial    | T1–T3       | `setTextureDescriptorHeap`, `setSamplerDescriptorHeap`: later draws and dispatches index the heap set (the shader ABI test, P2's painter); switching to another heap within one command buffer never ran                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHD7            | unverified | T3          | `probe.gpuav.pastTheSet`, `probe.gpuav.unwrittenSlots`: the layer misses an index past one heap; no debug mode                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHD8            | unverified | —           | No prototype invalidates the slots of a destroyed texture, nor types a slot by its last write: P1's emulated path keeps a sampled and a storage binding per slot and updates only the one a write selects, so a slot rewritten as storage keeps its old sampled view; oracles 9 and 31                                                                                                                                                                                                                                                                                                                                                         |
| RHP1            | unverified | —           | `assertSpirv` asserts rather than failing, and the path is chosen by build configuration, not reported; oracle 11                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHP2            | verified   | T1, T11     | `createRasterPso`, `createComputePso`; `nga.shaderAbi.rootLayoutPointersDescriptorSlots`; [P5's target ABI](../../research/rhi/experiments/p5-d-shaders/README.md#the-target-abi)                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHP3            | partial    | T1, T11     | The tests' roots use the scalar layout on every path (`nga.shaderAbi.rootLayoutPointersDescriptorSlots`); no schema is generated from a D struct, no offset is asserted against a golden layout, and no test puts a triple in a Metal struct; oracle 26                                                                                                                                                                                                                                                                                                                                                                                        |
| RHP4–RHP6       | unverified | —           | P4's friction list, row 2; [P2's findings](../../research/rhi/experiments/p2-painter/README.md#findings-for-the-rhi), items 3–4; oracles 11 and 13                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| RHP7            | unverified | T2          | The prototypes create depth-stencil states while recording (`setDepthStencil`; the Metal backend caches them per pool); states made before recording are not implemented                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHP8            | partial    | T11         | `nga.rootData.dShader`: D shaders bind as Slang's for buffers on the heap path; no D textures, and no emulated-path or Metal D modules; oracle 17                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHP9            | partial    | T3, T5, T12 | The emulated-path headers and SPIR-V of [P4a's shader ABI](../../research/rhi/experiments/p4a-kosmickrisp/README.md#the-shader-abi); oracle 17. With every index non-uniform, the tests and P2's frames pass on RADV and lavapipe (T12); KK and MVK ran the shaders before that marking and must run them again                                                                                                                                                                                                                                                                                                                                |
| RHP10           | verified   | T2, T5      | [The Metal backend](../../research/rhi/experiments/p1-nga-port/src/nga/metal/backend.d); P1's tests and P2's frames on Metal; oracle 17                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHP11–RHP12     | unverified | —           | The Vulkan backend asserts a 16-byte root alignment and skips a null push, leaving the previous root in place; no atomics test. P5's `root_data.comp.spv` adds a 32-bit index straight into a signed pointer access chain, so an index from `0x80000000` addresses memory before the pointer; oracles 23 (S5) and 26                                                                                                                                                                                                                                                                                                                           |
| RHC1–RHC2       | partial    | T1–T3       | `createCommandPool`, `resetCommandPool`; the tests record one thread per pool, submit once, keep roots until the point and reset after it; nothing detects a violation without the debug mode, and no prototype distinguishes what is pinned at recording from what is pinned at acceptance (RHI-D19; oracle 23, L3)                                                                                                                                                                                                                                                                                                                           |
| RHC3            | verified   | T1–T3       | `beginRenderPass` asserts one to eight colour attachments and sets the viewport, scissor and depth-stencil defaults, which the render-continuation and painter draws rely on; a `set` call outside a pass is overwritten by the next `beginRenderPass`                                                                                                                                                                                                                                                                                                                                                                                         |
| RHC4            | partial    | T2          | The Metal backend requires the rebind; the Vulkan backend accepts a dispatch without it; no PSO-less check (oracle 9)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHC5            | partial    | T1–T3       | `nga.renderContinuation.parallelSegmentsTimestampsPoolReuse` submits its segments together, in order, with one description; nothing detects a violation, or a segment begun with another description, without the debug mode (oracle 30)                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHC6            | partial    | T1–T3       | `drawIndexed`, `drawIndirect`, `drawIndexedIndirect`, `dispatchIndirect` take GPU ranges: `nga.commandAddresses.indexedIndirectOffsetsAndStrides`; a range across heaps (RHM4) or off its argument's alignment is not checked; nothing reports a shader write over its own command's index data or indirect arguments (commands section 2); oracle 31                                                                                                                                                                                                                                                                                          |
| RHC7            | partial    | T1          | `copyMemory`, `copyMemoryToTexture`, `copyTextureToMemory`; no texture-to-texture copy or blit (P2's findings, item 5)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| RHC8–RHC9       | partial    | T2, T3      | `writeTimestamp`, `readTimestamps`; `probe.timestamps.insideRenderPass` reproduces KK's zeros; unwritten entries read back as times, and no precision class is reported                                                                                                                                                                                                                                                                                                                                                                                                                                                                        |
| RHC10–RHC11     | unverified | —           | No prototype checks where a command is recorded, nor poisons a command buffer on failure; oracles 9 and 10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHS1, RHS3–RHS6 | partial    | T6          | `barrier`; every correct variant of [`scenarios.d`](../../research/rhi/experiments/p3-sync/src/scenarios.d) correct on RADV (200 iterations) and lavapipe (50, without the cross-queue scenarios: lavapipe has no compute-only queue); the corpus never ran on Metal or KK. The stage-exact visibility of RHS1 and the waits RHS5 requires on one queue are checked by no prototype, and P3's `Tracker` accepts a fragment read made visible to the vertex stage only (oracle 25)                                                                                                                                                              |
| RHS2            | partial    | T2          | The Metal backend asserts outside render passes; the Vulkan backend accepts a barrier inside one                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RHS7            | partial    | T6          | As RHS1: RADV and lavapipe only; Metal and KK are the gap                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHQ1, RHQ4      | partial    | T6, T8      | `submit`, `waitTimeline`, `queryTimeline`, `createTimelineSemaphore`, as every T1 test uses them; P3's cross-queue scenarios wait on timelines, with the compute queue after the general ones on RADV; `p6 loss`: a query returns the value reached, a bounded wait `timeout`; copy-only queues never ran; the certificate RHQ4 now gives rests on RHQ3, which no prototype enforces; no prototype orders a submission after an observation without a wait (RHI-D18), and P3 waits on the GPU for every cross-submission access (oracle 23, L3); no test fixes the observations a submission inherits at the entry of its call; oracle 23 (L3) |
| RHQ2            | partial    | T6, T8      | `submit`, as above; a submission with no command buffers, and a barrier ordering two command buffers of one submission, never ran                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHQ3            | unverified | T1, T8      | The prototypes let any queue signal any timeline (`submit`) and bound no step; their runs signal increasing values, one timeline per queue in P3, but nothing enforces it; oracle 27                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHQ5            | partial    | T8          | Loss as a value: `submit`, `waitTimeline`, `queryTimeline`, `waitIdle` in `p6 loss`, `Presenter`'s present and acquire after `injectDeviceLossNow` (lavapipe, X11). Every call is `nothrow` and present is `@nogc`, but `acquire` is not: its swapchain rebuild allocates on the GC (checked at compile time in `p6 loss`'s source)                                                                                                                                                                                                                                                                                                            |
| RHQ6            | partial    | T8          | `waitIdle` drains under injected loss, and a failed wait (`injectWaitIdleFailures`) reports its own error, not `deviceLost`; never observed after a real hang                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHQ7            | verified   | T8          | `deviceGeneration`; [P6's loss results](../../research/rhi/experiments/p6-present/README.md#device-loss)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHQ8            | partial    | T8          | Destruction after the drain runs in T8. `destroyGpuHeap`, `destroyTexture` and the other destroy calls release native objects at once on a lost device too; destroying between an injected loss and `waitIdle`, deferred to the drain and child first, is neither implemented nor tested                                                                                                                                                                                                                                                                                                                                                       |
| RHQ9            | partial    | T8          | `injectDeviceLoss`, `injectDeviceLossNow`; every call reports the injected loss, but no real loss was observed to compare its effects with (RHQ6)                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHQ10           | partial    | T8          | `RetireQueue`, `retireQueueChecks`: run-once, point order on one timeline (also interleaved with another, while it moves), the order retired across two, and a failed query on a second timeline, all on fake timelines; never on two real semaphores; oracle 14                                                                                                                                                                                                                                                                                                                                                                               |
| RHQ11, RHQ13    | partial    | T8          | `RetireQueue`; [P6's join latencies](../../research/rhi/experiments/p6-present/README.md#join-on-cancel); cancellation joining every accepted point rests on RHQ14, which no prototype implements                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHQ12           | partial    | T8          | `RetireQueue`'s join returns `deviceLost` and holds releases; the caller's `waitIdle`, then `releaseAfterDrain`, runs them; injected loss only                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                 |
| RHQ14           | unverified | T8          | `submit` returns one error for every failure, including a failure after the native call accepted the work; oracle 10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHQ15           | unverified | T8          | `injectWaitIdleFailures` makes `waitIdle` fail and be retried; no quarantine; oracle 8                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                         |
| RHQ16           | unverified | T8          | No prototype keeps a timeline's host state alive for a waiter woken by the loss, nor pins a commit-feedback handler's context; oracle 8; no prototype fixes the outcome of a submission paused before the native call while another thread observes the loss; oracle 23 (F1)                                                                                                                                                                                                                                                                                                                                                                   |
| RHW1            | partial    | T7          | `Presenter`: one window per run on X11 and Wayland; several windows, a lost surface, and AppKit, Android and Win32 surfaces never ran                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| RHW2–RHW7       | partial    | T7, T8      | `Presenter`, `AcquireResult`, `waitPresented`, `submitExtended`; Vulkan only, on Xvfb, Weston and headless Weston; no Metal presenter (Q8). No lease or acquisition serial; after a loss the presenter is recreated, not reattached (RHW7)                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHW8            | partial    | T7          | `PresenterDesc` takes the mode at creation; a mode the surface lacks falls back instead of failing; oracle 22                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHW9            | unverified | T7          | `Presenter` reports a failure to borrow the display after the submission was accepted as a failed present, and marks a present pending whatever it returned but loss, so a failed present can leave its fence unsignalled; oracle 23 (P1); it resets the present fence after the work was accepted and ignores the result, and retries no cleanup step; oracles 10 and 23 (F1, P1)                                                                                                                                                                                                                                                             |
| RHB1–RHB2       | verified   | T1          | [The Vulkan backend](../../research/rhi/experiments/p1-nga-port/src/nga/vulkan/backend.d); oracle 18                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHB3–RHB9       | partial    | T3, T5, T12 | `usesHeapEmulation`, `heapEmulationCounts`; the emulated path also passes on RADV and lavapipe (T12); the path is chosen by build configuration and environment, not by device creation against RHB16's predicates; oracle 18                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RHB10–RHB13     | partial    | T2, T5      | The Metal backend; P1's tests on Metal, except the timestamp entry the driver leaves unwritten. RHB12 now covers every pair of stages, and the hazard corpus never ran on Metal; oracle 18                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| RHB14           | partial    | T2, T3      | The Metal and `-di` configurations of [P1's recipe](../../research/rhi/experiments/p1-nga-port/dub.sdl); Metal is the default without a presenter; oracle 18                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RHB15           | partial    | T4, T5      | Within tolerance on RADV, lavapipe, Metal and KK but for text-lab's loupe (no blit); the corpus part is RHS7's gap                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| RHB17           | unverified | T8          | The prototypes treat `vkDeviceWaitIdle`'s return after an injected loss as the drain; no Metal drain, and P1's Metal backend signals an empty join's events outside any commit; oracle 8                                                                                                                                                                                                                                                                                                                                                                                                                                                       |
| RHB16           | partial    | T12         | `inspectEmulationCandidate` checks most of the emulated path's predicates, `descriptorBindingUpdateUnusedWhilePending` included, on the path the build selects; device creation does not select between the paths; oracles 16 and 30                                                                                                                                                                                                                                                                                                                                                                                                           |
| RHV1, RHV4      | unverified | —           | [P3's recommendation](../../research/rhi/experiments/p3-sync/README.md#the-validation-question); oracles 9 and 15                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| RHV2–RHV3       | partial    | T6          | `Tracker` in [`tracker.d`](../../research/rhi/experiments/p3-sync/src/tracker.d); accesses declared by the harness, not by pipelines; oracle 19. Its replay is not RHV3's: a wait by an unrelated queue clears a hazard for every queue, a first read of an uninitialized texture goes unreported, and two heaps' textures at one offset collide (oracle 25)                                                                                                                                                                                                                                                                                   |
| RHV5            | partial    | T6          | `Tracker`: 25 of 25 broken variants, none of the correct ones; no programmer-error corpus                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                      |
| RHV6            | partial    | T1–T5       | Clean on RADV, lavapipe and KK under the layers, and on Metal under API and shader validation ([`validation-d-tests.txt`](../../research/rhi/experiments/p4-metal/results/validation-d-tests.txt), [`validation-painter.txt`](../../research/rhi/experiments/p4-metal/results/validation-painter.txt)); GPU-assisted validation does not compile on MVK; oracle 20                                                                                                                                                                                                                                                                             |
| RHV7            | verified   | T6          | `usesClassicCommands`; P3's twin runs; oracle 21                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| RHV8–RHV9       | unverified | —           | `Tracker` reports one kind of hazard and has no host-access announcements; oracles 19 and 25                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                   |
| RAL1–RAL2       | verified   | T9          | `Extent`, `isRangeAllocator`; `extent.basics`, `extent.concept`, `combinators.segregator.unitMismatchRejected`, `compose.everyPairTwoDeep`, `allocatorList.whatDropsAPendingSpace`                                                                                                                                                                                                                                                                                                                                                                                                                                                             |
| RAL3            | verified   | T9          | `hasPrimitive`, `hasPrimitiveIn`; `extent.capabilityTraits.signatureMismatch`, `extent.capabilityTraits.exactTypes`, `extent.capabilityTraits.introspected`, `extent.capabilityTraits.templatesAndReceivers`, `matrix.malformedPrimitivesThroughEveryCombinator`, `extent.capabilityTraits.privateOverloadsDoNotCount`, `matrix.retiring.voidClockOverBindings`, `compose.everyPairTwoDeep`                                                                                                                                                                                                                                                    |
| RAL4–RAL5       | verified   | T9          | `HostArray`, `MaskedArray`; `safety.tupleofYieldsNothingToReadThrough`, `safety.reviewSequencesDoNotCompile`, `safety.trustedMembersRestOnSystemFields`, `safety.booksStayWithTheirHost`, `safety.constructorCalledAgain`, `safety.onlyPlainValues`, `safety.hooksThatThrow`, `bound.failedPlacementKeepsEarlierUndo`, `compose.everyPairTwoDeep`                                                                                                                                                                                                                                                                                              |
| RAL6            | verified   | T9          | `tryRoundUp`, `granulesOf`; the model tests; `extent.checkedArithmetic`, `bump.expandNearUlongMax`, `bitmap.hugeRequestsNeverWrap`, `offsetHeap.hugeRequestsAndWideAlignments`, `tlsfHeap.hugeRequestsNeverWrap`, `tlsfHeap.alignedPaddingPast32Bits`, `combinators.segregator.expandNearUlongMax`                                                                                                                                                                                                                                                                                                                                             |
| RAL7–RAL9       | verified   | T9          | `BumpRange`, `BitmapBlocks`, `OffsetHeap`; `model.bumpRange`, `bump.alignedPaddingPinsEarlierExtents`, `model.bitmapBlocks.heap`, `model.offsetHeap.bytes`, `offsetHeap.alignedAllocateIsComplete`, `offsetHeap.capFailsAlignedRequests`; `equivalence.bitmapBlocksVsPhobosBitmappedBlock`; [placements](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt)                                                                                                                                                                                                                                                                    |
| RAL10           | partial    | T9          | `Retiring`; `model.retiring`, `retiring.parentRefusesOutOfOrderFree`, `retiring.refusedWhenAlreadyDue`, `retiring.overBoundReleasesOnce`, `retiring.failedRequestStillCollects`, `retiring.voidClockOverBound`, `retiring.allocateAllAndExpandCollectFirst`, `equivalence.retiringAtReachedPointsIsTheParent`; the prototype keeps a refused free and offers it again, which RAL10 now forbids: a refused free is dropped, and a retirement of an extent not live in the parent is refused at admission (oracle 28)                                                                                                                            |
| RAL11           | verified   | T9          | `Bound`; `bound.texturesByRequirements`, `bound.exhaustedParentPlacesNothing`, `bound.failedPlacementAcquiresNothing`, `bound.failedPlacementKeepsEarlierUndo`, `bound.failedPlacementOverFrameRing`, `retiring.overBoundReleasesOnce`, `allocatorList.objectsGoBeforeTheirHeap`, `compose.everyPairTwoDeep`                                                                                                                                                                                                                                                                                                                                   |
| RAL12–RAL13     | verified   | T9          | `AllocatorList`, `FrameRing`; `model.allocatorList`, `allocatorList.strideAndAlignment`, `allocatorList.spacesStayInTheirStride`, `allocatorList.objectsGoBeforeTheirHeap`, `allocatorList.whatDropsAPendingSpace`, `frameRing.threeFramesInFlight`                                                                                                                                                                                                                                                                                                                                                                                            |
| RAL14           | partial    | T9          | `Segregator`, `StatsCollector`, `FallbackAllocator`; `combinators.statsCollector.counts`. A fallback over two parents with the same coordinates hands out one extent twice (RAL17); oracle 28                                                                                                                                                                                                                                                                                                                                                                                                                                                  |
| RAL15           | partial    | T9          | `TlsfHeap`, `MaskedView`; `model.tlsfHeap.bytes`, `model.tlsfHeap.paged`, `tlsfHeap.alignedAllocateIsComplete`, `tlsfHeap.maxAllocationsAndBookkeeping` (both formulas, a power-of-two cap), `tlsfHeap.paged.leafExhaustion`, `tlsfHeap.paged.foreignExtentInAnUnmadeLeaf`, `equivalence.tlsfHeapPlacesAsOffsetHeap`. The heap has no `isLive` and accepts a free repeated inside a merged free range, in debug and optimized builds (oracle 28)                                                                                                                                                                                               |
| RAL16           | partial    | T9          | [`bench-d.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-d.txt) against [`bench-cpp.txt`](../../research/rhi/experiments/p7-range-alloc/results/bench-cpp.txt), checked by `checkRal16`: net 100.5–136.4 against 107.1–152.9 instructions (6.2–10.8 % fewer), 6.2–18.3 against 8.1–19.9 ns, the same failures and placements; measured without the exact double-free detection RAL17 now requires, so R1 measures again (RHI-D23)                                                                                                                                                                                           |
| RAL17           | partial    | T9          | `OffsetHeap` reports a double free (RAL9); `TlsfHeap` refuses a free whose first or last granule already bounds a free range, which misses a free repeated inside a merged range; `Retiring` refuses only a duplicate still queued, so a retirement repeated after the first reached the parent frees a later owner's slot; `FallbackAllocator` does not require disjoint spaces; P7's `BitmapBlocks` and `OffsetHeap` do not define the `isLive` RAL17 now requires; oracle 28                                                                                                                                                                |
| RAL18           | unverified | T9          | P7's `Bound` restores a snapshot after a failed placement and calls `release` after the parent took the extent back, and detects no reentry: a hook that allocates through its own binding duplicates or reissues a slot (an independent review's witnesses, 2026-12-19); oracle 28                                                                                                                                                                                                                                                                                                                                                            |

## 5. Limits of the evidence

- **Prototypes are not the library.** Every `verified` row says that the
  model can meet the obligation; the library must meet it again under its
  own tests.
- **One discrete GPU.** All hardware results come from one RDNA 4 card,
  which forgives weakened barriers and keeps compression metadata coherent.
  The aliasing and layout rules need a GPU that does neither.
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
