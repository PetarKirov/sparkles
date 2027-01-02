---
status: draft
owner: sparkles:rhi
reviewed: 2027-01-02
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
the backend's, or that is truncated or malformed as a container, **must**
fail and return null. A SPIR-V module that declares a capability its path
forbids (RHP2, RHP9) **must** be rejected the same way, and the report to the
diagnostic callback **must** name a forbidden capability the module declares
and the selected path, and on the heap path the feature the device leaves off
for it. Any other mismatch with the path's interface, and any other capability
whose
feature the device does not enable, is a programmer error.

_Rationale:_ Nothing in a stage description says which interface it was
built for, and the two Vulkan paths share a container format. Keying the
binaries on a reported path makes the choice the program's, at one place,
instead of a crash in the driver's parser.

**RHP2: The heap-path interface.** On the Vulkan heap path a module's root
**must** be the `Uniform` or read-only storage block at descriptor set 0,
binding 0, which the backend sources from the pushed root address. Textures
and samplers **must** be reached through the resource and sampler heaps
(`DescriptorHeapEXT`, `UntypedPointersKHR`). A module **must not** declare
`RuntimeDescriptorArray`, `SampledImageArrayNonUniformIndexing` or
`StorageImageArrayNonUniformIndexing`, whose features this path does not
enable ([RHB1](./backends.md#_1-vulkan-with-descriptor-heaps)). A buffer-only
module **must** need no capabilities beyond `Shader` and
`PhysicalStorageBufferAddresses`, but that a mesh and a task stage's also
declares its stage's own, `MeshShadingEXT`, which a device that reports mesh
shading enables.

**RHP9: The emulated-path interface.** On the emulated Vulkan path the root
**must** be a 64-bit physical-storage-buffer pointer at offset 0 of a push
constant block, followed by the 32-bit base slots of the bound texture and
sampler heaps, which the shader adds to every descriptor index. Samplers,
sampled images and storage images **must** be runtime-sized arrays at set 0,
bindings 0, 2 and 3. Every access through those arrays **must** carry the
`NonUniform` decoration on the operand Vulkan's runtime SPIR-V rules
(10148–10149) require it on: the resource or sampler operand the access
uses, after every access chain, load, combination into a sampled image and
copy from the array, not only on the index, which **may** be marked too.
The heap path lets the lanes of one invocation group index different
slots, and a descriptor array does not without that decoration. Such a
module **may** declare `Int64`, `RuntimeDescriptorArray`, `ShaderNonUniform`,
`SampledImageArrayNonUniformIndexing` and
`StorageImageArrayNonUniformIndexing`, and **must not** declare
`DescriptorHeapEXT` or `UntypedPointersKHR`.

**RHP10: The Metal interface.** On Metal the root **must** be the buffer at
argument-table index 0, the texture heap's base resource identifier at index
1 and the sampler heap at index 2; a shader forms a texture handle as the
base identifier plus its index.

**RHP3: One wire schema.** Root data, and every struct a shader reads
through a pointer, **must** have one byte layout on every path: the layout
of the D struct it is generated from, which the shader's declaration
**must** match field for field. The layout **must** be little-endian, with
each scalar of 1, 2, 4 or 8 bytes at a multiple of its size, no padding but
what the D struct declares, arrays at a stride of their element's D `.sizeof`, tail padding included,
which the shader's declaration **must** match,
and matrices as arrays of column vectors. Vectors **must** have 2 or 4
components, aligned to their size; a triple **must** be an array of three
scalars, never a 3-component vector, because Metal's `float3` takes 16
bytes and Vulkan's scalar layout 12. A GPU pointer **must** be 64 bits,
aligned to 8, and what it points to **must** itself meet this schema, checked
wherever a schema holds the pointer, and be no array: an array behind a
pointer **must** be wrapped in a struct, so that stepping the pointer steps by
the array's size. Two different structs of one name in the generated
declarations **must** be an error at compile time. A backend's declaration
**may** spell a pointer as a 64-bit unsigned integer in the same place, which
the shader casts where it uses it. A schema's size and its
alignment **must** be reported apart,
and the generated D code **must** assert every field's offset, every array's
stride and the struct's size.

**RHP11: Addresses, indices and null.** A root address **must** be a
multiple of the capability `rootAlignment`, which is at least 16, at least
the root schema's alignment (RHP3) and at least every native minimum for
the way the backend binds a root, and **must** lie in a live GPU heap of
the same device. A PSO **must** state at creation
whether its shaders read a root, and the debug mode's declaration of one
that does names the root's byte ranges and the stages that read them
([RHV2](./debug.md#_1-the-tracker)); a draw or dispatch whose PSO reads none
**may** pass null, and the backend **must** then pass the shader a null
address, never a previous draw's; any other null root is a programmer
error. An access through a pointer **must** stay within the GPU heap the
pointer points into (RHM4). Indices that step a pointer, and descriptor
indices, **must** be unsigned 32-bit values. A portable shader **must** keep
an index that steps a pointer below 2^31, and the pointer plus the index
times the stride, plus the access's width, within the heap; the compiled
address arithmetic **must** compute that sum without wrapping or sign
extension. Indices from 2^31 up **may** be used only where the capability
`largeIndices` is reported, by a module compiled for it, which **may** use
`Int64` beyond RHP2's list; a device reports `largeIndices` only where
`shaderInt64` is enabled.

_Rationale:_ Vulkan requires a pushed address read as a uniform or storage
block to meet the device's minimum alignment for that kind of block, so a
root placed at a heap's base plus 4 is invalid even though its layout is
right. A sign-extended index past `0x80000000` addresses memory before the
pointer: the D shader compiler adds a 32-bit index straight into
`OpPtrAccessChain`, whose element operand is signed, so at stride 4 the
index `0x80000000` addresses 8 GiB before the pointer instead of after it.
A buffer-only module may not need `Int64` on the heap path (RHP2), which
rules out widening every index.

**RHP12: Atomics and invocations.** The invocations of one draw or dispatch
**must** be treated as unordered. A shader **may** use atomic operations
only on naturally aligned 32-bit integers in GPU heap memory — add,
exchange, compare-exchange, minimum, maximum, and, or and xor, each
returning the previous value — with relaxed ordering at device scope, and
only where the capability record reports them. Overlapping accesses by
different invocations of one command, one of them a write, **must** all be
such atomics ([section 2 of commands](./commands.md#_2-synchronization)). An atomic **must not** be relied on to publish
other data, and no invocation **may** wait for another workgroup's
progress. Data one dispatch publishes for another **must** cross a barrier
within a submission (RHS1), or the barriers or waits RHS5 names between
submissions; an observation orders no device work.

**RHP4: Workgroup size.** A compute, a mesh and a task stage each has a
workgroup size, stated beside its binary, which **must** equal the size the
shader was compiled with. This holds for each of them apart; a vertex or a
fragment stage, and one left out, has none, and what is stated there is
ignored. A size whose three components are zero is unstated and asks for the
binary's.

Where the binary records the size so that the backend can read it, the backend
**must** take it from the binary and reject a different stated one. Where the
binary does not record it (Metal), the stated size is authoritative, a
mismatch is a programmer error the debug mode cannot see, and an unstated one
**must** be refused. A Vulkan module that records it in a form the backend
does not evaluate, as a specialization constant, **must** be refused, whatever
is stated, and so **must** a stated size with one or two components of zero on
every path. Each of these creations returns null with `invalidArgument`, and
one whose size, stated or the binary's, is past the device's limits null with
`unsupported`
([RHI-D263](./decisions.md#rhi-d263-each-stage-with-workgroups-has-its-size)).

_Rationale:_ Vulkan ignores the stated size and Metal uses only the stated
size, so a wrong value is harmless on one and silently wrong on the other. An
unstated one that Metal took for 1×1×1 would run one lane of a shader written
for eight.

## 2. Pipeline state

**RHP5: Raster state.** A raster PSO **must** take one vertex stage, or a mesh
stage and, where the program gives one, a task stage before it, where the
capability record reports mesh shading (creation with either elsewhere
**must** fail with `unsupported`),
one fragment stage (creation without one **must** fail with
`invalidArgument`), at most eight colour target formats with a blend state and
a write mask each, an optional depth-stencil format, rasterization state and a
primitive topology. A write mask's four low bits choose red, green, blue and
alpha, in that order from the lowest, and its other bits **must** be zero. The
topologies **must** include triangle lists and triangle strips. The front
face, culling and the fields a description leaves
out are [RHG13 and RHG14](./SPEC.md#_5-the-portable-profile).

_Rationale:_ A quad drawn as a triangle list runs six vertex invocations
where a strip runs four. That is the leading suspect for the 12–27 % GPU-time
gap of text-heavy frames on RADV.

**RHP6: Blend constants.** A raster PSO **must** be able to read its blend
factors' constant colour from dynamic state set while recording by
`setBlendConstants`. The blend factors **must** include the constant colour,
one minus it, the constant alpha and one minus it. A pass starts with the
constants at zero ([RHG14](./SPEC.md#_5-the-portable-profile)), so a draw
before any setter has a defined result.

_Rationale:_ Without it, each blend mode a painter needs costs one PSO per
target format.

**RHP7: Depth and stencil states are made before recording.**
`createDepthStencilState(device, desc)` **must** return a state object, or
null on failure, and `setDepthStencil` **must** take one and apply it to
later draws in the render pass. Recording **must not** create native depth
or stencil objects.

_Rationale:_ Metal's depth and stencil state is immutable, and creating it
lazily while recording made recording fallible in the middle of a pass,
with no good answer for the draws after a failure. Created ahead, a failure
is an ordinary null at setup.

## 3. Shader sources

**RHP8: Two source languages, one interface per path.** Slang modules and D
modules compiled by `sparkles:shaders` **must** both meet the interface of
each path they are built for, and a host **must** be unable to tell which
language produced a module from its bindings. D modules **must** cover
buffers on the heap path; D modules that read the descriptor heaps, and D
modules for the emulated and Metal paths, are deferred to the toolchain work
of [the plan](./PLAN.md#later).
