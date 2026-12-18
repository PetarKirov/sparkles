---
status: draft
owner: sparkles:rhi
reviewed: 2026-12-14
---

# `sparkles:rhi` — Pipelines and the shader interface

## Introduction

A pipeline state object (PSO) is a compiled shader plus the little fixed
state the hardware still needs: target formats, blending, rasterization and
depth tests. Everything a shader reads arrives through its
[root](../../glossary.md#root-pointer), so a PSO has no binding layout to
declare, and one PSO serves every draw that uses the same shaders and state.

The library compiles no shaders. It takes binaries that Slang or
`sparkles:shaders` produced, and this page states the binary interface they
must meet: where the root is, how pointers and descriptor indices are
expressed, and which capabilities a module may use. The host API is the same
on every path, but the binary interface is not. On the Vulkan heap path the
root is a uniform block the driver sources from a pushed address; on the
emulated path no such mapping exists, so the root is a pointer in a push
constant and textures are indices into one descriptor array. A program
therefore compiles each shader once per path it supports and gives the
device the binaries of the path it reports.

## 1. Shader binaries

**RHP1: One binary per path.** The capability record **must** name the
device's path: Vulkan heap, Vulkan emulated or Metal. A shader stage **must**
be given as a binary built for that path: SPIR-V words meeting RHP2 for the
Vulkan heap path, SPIR-V words meeting RHP9 for the emulated path, a metallib
archive for Metal. Creating a PSO from a binary whose container format is not
the backend's **must** fail and return null; a SPIR-V module built for the
other Vulkan path is a programmer error the backend **may** detect.

_Rationale:_ Nothing in a stage description says which interface it was
built for, and the two Vulkan paths share a container format. Keying the
binaries on a reported path makes the choice the program's, at one place,
instead of a crash in the driver's parser.

**RHP2: The heap-path interface.** On the Vulkan heap path a module's root
**must** be the `Uniform` or read-only storage block at descriptor set 0,
binding 0, which the backend sources from the pushed root address. Textures
and samplers **must** be reached through the resource and sampler heaps
(`DescriptorHeapEXT`, `UntypedPointersKHR`). A buffer-only module **must**
need no capabilities beyond `Shader` and `PhysicalStorageBufferAddresses`.

**RHP9: The emulated-path interface.** On the emulated Vulkan path the root
**must** be a 64-bit physical-storage-buffer pointer at offset 0 of a push
constant block, followed by the 32-bit base slots of the bound texture and
sampler heaps, which the shader adds to every descriptor index. Samplers,
sampled images and storage images **must** be runtime-sized arrays at set 0,
bindings 0, 2 and 3. Every texture and sampler index **must** be marked
`NonUniform`, because the heap path lets the lanes of one invocation group
index different slots and a descriptor array does not without it. Such a
module **may** use `Int64`, `RuntimeDescriptorArray`, `ShaderNonUniform` and
the sampled- and storage-image array non-uniform indexing capabilities, and
**must not** use the descriptor-heap or untyped-pointer capabilities.

**RHP10: The Metal interface.** On Metal the root **must** be the buffer at
argument-table index 0, the texture heap's base resource identifier at index
1 and the sampler heap at index 2; a shader forms a texture handle as the
base identifier plus its index.

**RHP3: Root layout and pointers.** On every path the root's layout **must**
be the C layout of the host struct, byte for byte (Vulkan's scalar block
layout). A root member that is a GPU pointer **must** be a 64-bit pointer,
stepped by 32-bit indices.

**RHP4: Workgroup size.** A compute PSO's workgroup size **must** equal the
size the shader was compiled with. Where the binary records it, the backend
**must** take it from the binary and reject a different stated size; where
the binary does not record it (Metal), the stated size is authoritative and
a mismatch is a programmer error the debug mode cannot see.

_Rationale:_ Vulkan ignores the stated size and Metal uses only the stated
size, so a wrong value is harmless on one and silently wrong on the other.

## 2. Pipeline state

**RHP5: Raster state.** A raster PSO **must** take one vertex or mesh stage,
one fragment stage, at most eight colour target formats with a blend state
each, an optional depth-stencil format, rasterization state and a
primitive topology. The topologies **must** include triangle lists and
triangle strips.

_Rationale:_ A quad drawn as a triangle list runs six vertex invocations
where a strip runs four. That is the leading suspect for the 12–27 % GPU-time
gap of text-heavy frames on RADV.

**RHP6: Blend constants.** A raster PSO **must** be able to read its blend
factors' constant colour from dynamic state set while recording.

_Rationale:_ Without it, each blend mode a painter needs costs one PSO per
target format.

**RHP7: Depth and stencil state are dynamic.** `setDepthStencil` **must**
apply to later draws in the render pass. A backend whose native depth and
stencil state is immutable **may** cache one native object per combination
and create one while recording; a failure to create it **must** reach the
diagnostic callback and the draw **must** be skipped.

## 3. Shader sources

**RHP8: Two source languages, one interface per path.** Slang modules and D
modules compiled by `sparkles:shaders` **must** both meet the interface of
each path they are built for, and a host **must** be unable to tell which
language produced a module from its bindings. D modules **must** cover
buffers on the heap path; D modules that read the descriptor heaps, and D
modules for the emulated and Metal paths, are deferred to the toolchain work
of [the plan](./PLAN.md#later).
