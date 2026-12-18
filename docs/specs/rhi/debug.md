---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Debug mode

## Introduction

The Khronos validation layers check a Vulkan program's synchronization by
tracking resources: which buffer or image each command touches. This API
has almost none to track. Shaders reach memory through pointers in their
root, and copies, index binds and indirect arguments go through
device-address commands, which the synchronization validation layer does not
see either. A program in this model can therefore run clean under every
layer and still race. Tested hardware is no better judge: RADV forgives
weakened barriers, and lavapipe runs one command at a time.

The library's answer is a debug mode inside the RHI. It knows what the
layers do not: the address ranges each command touches, the barriers and
timeline waits between them, and, from each pipeline's declaration, what
each shader reads and writes through its root. Checking the program against
the contract then becomes a replay of each submission over address ranges.
Whether a Vulkan validation layer of the project's own would add anything is
[open question Q4](./decisions.md#q4-a-validation-layer-of-our-own).

## 1. The tracker

**RHV1: Enabling.** The debug mode **must** be selectable per device at
creation and **must not** change any result a correct program observes when
selected. When it is not selected, recording a draw **must** cost no more
than 2 % over a build without the debug mode, measured as the median CPU
time per draw of the per-draw benchmark (100 000 draws, median of 5 rounds
of 15 runs) on the same machine.

**RHV2: Declared accesses.** A pipeline **must** be able to declare, for each
pointer and each descriptor-slot index in its root, whether the shader reads
or writes through it, and over how many bytes or slots. The debug mode
**must** treat an undeclared pipeline as reading and writing nothing, and
**must** say so once per pipeline.

_Rationale:_ The tracker can only be as sound as the declarations. Typed
GPU pointers in D roots can derive them; where no typed root exists, the
declarations are the program's.

**RHV3: Replay at submission.** At each submission, the debug mode **must**
replay its command buffers over the address ranges they and their declared
shader accesses touch, apply each barrier's scopes, and report every pair of
conflicting accesses that no barrier or timeline wait orders. It **must**
also check CPU accesses against the timeline points the CPU has waited for,
and the aliasing rule of [RHM9](./memory.md#_2-texture-heaps-and-placement).

## 2. What the debug mode checks

**RHV4: Programmer errors.** Besides hazards, the debug mode **must**
report: a barrier inside a render pass (RHS2); a draw or dispatch with no
PSO ever bound in its command buffer, a dispatch after a render pass with
no `bindPso` since, and a draw in a render pass that relies on a PSO bound
before that pass began (RHC4); a GPU range that spans two heaps (RHM4);
a declared descriptor index at or past its heap's capacity, or naming a slot
never written (RHD7); a slot or memory written by the CPU while a pending
submission reads it (RHD4, RHS4); a texture read before
`initializeTexture` (RHM8); and an object destroyed while a pending
submission uses it (RHG4).

**RHV5: Corpus acceptance.** On the [hazard
corpus](../../glossary.md#hazard-corpus), the debug mode **must** report
every broken variant and nothing on any correct one. On a programmer-error
corpus — one program per error RHV4 lists, each with a correct twin that
differs only in that error — it **must** report each error exactly once, at
the offending command, and nothing on the twins.

## 3. The validation layers

**RHV6: Clean under the layers.** The library's tests, and each painter's
acceptance runs, **must** report no message other than a tool's notices about
its own settings, under each path's validation:

| Path            | Validation                                                                                        |
| --------------- | ------------------------------------------------------------------------------------------------- |
| Vulkan heap     | Khronos validation layer with synchronization and GPU-assisted validation                         |
| Vulkan emulated | the same, on each driver whose GPU-assisted shaders compile; synchronization validation otherwise |
| Metal           | Metal API validation and Metal shader validation                                                  |

A clean run is necessary, not sufficient: none of these tools sees hazards
through GPU pointers.

_Rationale:_ GPU-assisted validation fails to compile its instrumented
shaders through MoltenVK's SPIR-V translation, and Metal's validation was
never shown to notice a missing barrier.

**RHV7: The validation twin.** For testing only, the Vulkan backend **may**
lower its address commands to classic buffer commands, so that
synchronization validation sees hazards between two commands. The twin
**must not** be the default and **must not** change results.
