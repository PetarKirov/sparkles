---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-19
---

# `sparkles:rhi` — Delivery plan

## Introduction

This plan orders the delivery of [the specification](./SPEC.md). It is the
one milestone tracker; requirement text lives on the topic pages and evidence
in [testing.md](./testing.md). The research prototypes established that the
model is feasible on every backend, and the slices below build the library
from them, contract first, each with its own tests.

Each slice names its obligations, prerequisites, acceptance and exclusions.
The first slices are detailed; later ones stay coarse until the decisions
they depend on are made.

## Stage 0

The specification is a draft. Its gate requires:

- [ ] The owner accepts the scope, the library boundaries and the
      requirements, or names the changes.
- [x] A first cold read of the abstract and introduction, per
      [Writing Specification Prose](../../guidelines/spec-prose.md#test-the-opening-with-a-cold-read),
      and a first adversarial review; their findings are addressed.
- [x] A second cold read of the revised opening: the reader's restatement
      matched, apart from the abstract's omission of the emulated path,
      which the abstract now names.
- [x] A review of the revision by a reviewer other than the author; its
      findings are addressed.
- [x] Publication checks: sidebar, glossary and spec-evidence checks pass.
- [x] An independent architecture review of the draft (2026-12-19). The
      owner's decisions RHI-D9 to RHI-D17 answer its questions, and the
      revision addresses its findings.
- [x] A review of the revision against those findings, by a reviewer other
      than the author: two rounds, cleared on 2026-12-19.

No slice starts before the gate.

## Slices

### R1: Range allocators

**Obligations:** RAL1–RAL17. **Prerequisites:** none beyond the gate (RHI-D7
and RHI-D8 settle the extent and the package). **Deliverable:** the
allocators, moved from the prototype into `sparkles:range-alloc`, with the
interval-set models as the test suite and the trace benchmark as a
benchmark matrix that also replays the C++ allocator. **Acceptance:** every
model test passes through the test runner, with seeds retained; placements
equal the C++ allocator's on the recorded traces; RAL16's bound holds;
the ownership models (oracle 28) pass.
**Excludes:** thread safety, multiple clocks per retiring allocator.

### R2: The Vulkan heap path

**Obligations:** RHG1–RHG8, RHM1–RHM9, RHD1–RHD8, RHP1–RHP7, RHP11–RHP12,
the heap-path buffer half of RHP8, RHC1–RHC11, RHS1–RHS7, RHQ1–RHQ15 except
the presenter clauses of RHQ5 and RHQ8 (R5), RHB1–RHB2, and RHB15 and RHB17 for the heap
path. **Prerequisites:** R1.
**Deliverable:** `sparkles:rhi` with the Vulkan heap path, written to the
contract, with the ported functional tests, the hazard corpus and oracles 8
and 10 to 14 as its suite. **Acceptance:** the functional tests, every correct corpus
variant and the trace models S1–S5, L1–L2 and F1 (oracle 23) pass on
RADV and lavapipe, and the wire-schema goldens and allocation
instrumentation (oracles 26 and 29) pass; the layers report
nothing (RHV6); a minimal painter replays the recorded frames within
RHB15's tolerance on both drivers, against the reference canvas.
**Excludes:** presentation, the debug mode, other paths, D shaders that read the descriptor heaps.

### R3: The debug mode

**Obligations:** RHV1–RHV9, and the debug-mode halves of RHD7, RHM4, RHM9,
RHC4, RHS2 and RHG4. **Prerequisites:** R2. **Deliverable:** the tracker,
pipeline access declarations and the programmer-error corpus.
**Acceptance:** on lavapipe in CI, every broken corpus variant and every
programmer error is reported (at least one hazard per broken variant; each
programmer error in one diagnostic) and no correct program is; the tracker
probes (oracle 25), the timeline-order checks (oracle 27) and trace F2 of
oracle 23 pass; the overhead benchmark meets RHV1.
**Excludes:** declarations derived from typed roots.

### R4: Retiring texture and slot allocators

**Obligations:** RHM10. **Prerequisites:** R1, R2. **Deliverable:** a
retiring texture allocator over texture heaps and a retiring slot allocator
over descriptor heaps, both on the range allocators, with the adapters that
bind an extent to a texture or a slot. **Acceptance:** a
painter that redraws a recording ten times keeps its heaps and slots
constant from the first pass on, with every frame unchanged. **Excludes:**
allocation from several threads.

### R5: Presentation on Vulkan

**Obligations:** RHW1–RHW9 on the Vulkan paths. **Prerequisites:** R2.
**Acceptance:** the presentation runs on Xvfb, Weston and a real compositor
session read back every frame exact and match the compositor's screen; two
windows on one device, a resize, a zero-area window, a lost surface and an
injected device loss each run, as does trace P1 of oracle 23.
**Excludes:** the Metal presenter (R7), devices without swapchain present
fences (Q3).

### R6: The emulated Vulkan path

**Obligations:** RHB3–RHB9, RHB16, RHP9, and RHB15, RHB17 and RHS7
for the emulated path.
**Prerequisites:** R2; Q3 decides whether it also serves older devices.
**Acceptance:** the functional tests, the corpus and the painter replay pass
on KosmicKrisp and on lavapipe forced onto the emulated path, and
so do the concurrent descriptor copies (oracle 24). **Excludes:**
MoltenVK and pre-1.4 drivers until Q3.

### R7: Metal 4

**Obligations:** RHB10–RHB14, RHP10, RHB15, RHB17 and RHS7 for Metal, and the
Metal presenter once Q8 settles its contract. **Prerequisites:** R2, R3, Q8.
**Acceptance:** the functional tests, the hazard corpus and the painter replay
pass on an Apple GPU under Metal API and shader validation; the Metal
presenter meets the contract Q8 settles. **Excludes:** Metal before
Metal 4, and making Metal the macOS default before its presenter exists.

### R8: Painters

**Obligations:** none of this specification's; R8 is its consumer.
**Prerequisites:** R2, R4, R5. A painter on the library replaces the
reference canvas in one application, and moves to the redesigned UI backend
seam when that design settles. **Acceptance:** the application's recorded
frames stay within RHB15's tolerance against the canvas, and its CPU time
per frame on the GPU-facing half is no worse than the canvas's on RADV.
**Excludes:** the seam redesign itself.

### Later

D-specific improvements, each measured against the prototypes: typed GPU
pointers in roots (which feed RHV2), one struct shared by host and shader,
and capability checks by introspection. D shaders that read the descriptor
heaps, and D modules for the emulated and Metal paths (the rest of RHP8),
need toolchain work, tracked by the toolchain's own upstreaming process.
