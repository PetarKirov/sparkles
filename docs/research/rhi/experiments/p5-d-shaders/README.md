# P5: D shaders with GPU pointers

Prototype P5 of the [RHI prototypes](../README.md). It teaches the D shader
toolchain to write shaders for the "No Graphics API" model of
[P1](../p1-nga-port/): one root per draw or dispatch, which holds GPU pointers
to everything else. The toolchain is LDC's dcompute Vulkan target and the
SPIR-V backend of LLVM, both Sparkles forks. P5 then runs the D-compiled
SPIR-V in P1 in place of the Slang-compiled SPIR-V.

**The question:** can D replace Slang as the RHI's shader language?

## The answer in brief

- **For buffers, yes, and the GPU cannot tell the difference.** P1's bench
  quad (vertex and fragment shaders), its instanced variant and its
  `root_data` compute kernel are written in D. They compile to SPIR-V that
  binds exactly as Slang's does. P1 runs the modules unchanged, on RADV
  (RX 9070 XT) and on lavapipe. Readback checks pass: P1's `root_data` test
  and the benchmark's per-quad colour check. GPU time is equal to the
  timestamp's resolution on RADV: 1868.6 µs against 1869.2 µs for
  100 000 per-draw quads, and 155.3 µs against 155.4 µs for 100 000 instanced
  quads. On lavapipe both sit within its ±10 % noise. The validation layers
  report only their own settings notices, as for P1.
- **It took three fork changes, each with a regression test.** LDC gains a
  `RootBlock!T`, the root. LLVM's SPIR-V backend learns the pointee of a
  pointer that a struct holds (UV9), and steps a pointer by a 32-bit index
  without needing `Int64` (UV10). With them, a module needs exactly the
  capabilities Slang's does: `Shader` and `PhysicalStorageBufferAddresses`.
  No `Int8`, no `Int64`, and no device feature beyond P1's.
- **Textures are not there yet.** Reaching them as Slang does, through
  `SPV_EXT_descriptor_heap` and untyped pointers, needs a new LLVM lowering
  and an LDC intrinsic: about 1–2 weeks (The work that remains, below).
  Until then a D shader that samples binds images the old way, which a root
  block excludes.
- **One pointer-holding case still fails.** A `GlobalPointer` stored in the
  data that another pointer points at cannot be loaded yet, whether or not
  the type is recursive. A linked list is the typical case. The root's
  pointers, and pointer-free data behind them, work. Two reproducers are in
  `repro/` (sized below).

## The target ABI

The binary interface that P1's Vulkan backend expects. It is taken from
`createRasterPso`/`createComputePso` in `../p1-nga-port/src/nga/vulkan/backend.d`,
from `GPU_ROOT` in `shader.slang`, and from `spirv-dis` of the Slang-compiled
modules in `../p1-nga-port/shaders/spv/`:

| What               | Slang (`slangc -fvk-use-c-layout`)                                                                                                                                                                             | Required by P1                                                                                                                                                          |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The root           | `OpVariable Uniform` of a `Block` struct, `DescriptorSet 0`, `Binding 0`                                                                                                                                       | Set 0, binding 0, a uniform buffer or a read-only storage buffer (the mapping's `resourceMask`), sourced from `VK_DESCRIPTOR_MAPPING_SOURCE_PUSH_ADDRESS_EXT`, offset 0 |
| Root layout        | C layout, decorated `Offset`s (`BenchQuadRoot`: 0, 8, 16, 32, 40; a `uint[60]` at `ArrayStride 4`), which needs `scalarBlockLayout`                                                                            | The host's C struct, byte for byte; P1 enables `scalarBlockLayout`                                                                                                      |
| Pointers           | Root members of type `OpTypePointer PhysicalStorageBuffer %T`, `ArrayStride` = `sizeof(T)`; accessed by `OpPtrAccessChain` with a 32-bit index; loads `Aligned`                                                | `bufferDeviceAddress`; no `shaderInt64`, no `shaderInt8` (P1 enables neither)                                                                                           |
| Module             | `Shader`, `PhysicalStorageBufferAddresses`, `SPV_KHR_physical_storage_buffer`, `PhysicalStorageBuffer64 GLSL450`; SPIR-V 1.5                                                                                   | Vulkan 1.4 takes up to SPIR-V 1.6                                                                                                                                       |
| Entry points       | `vertexMain`, `fragmentMain`, `computeMain`, one stage per module                                                                                                                                              | Named by the caller; a module may hold several                                                                                                                          |
| Vertex index       | `SV_VertexID`: `VertexIndex − BaseVertex`                                                                                                                                                                      | P1's draws use first vertex 0                                                                                                                                           |
| Textures, samplers | `OpUntypedVariableKHR` with `BuiltIn ResourceHeapEXT`/`SamplerHeapEXT`, `OpUntypedAccessChainKHR` over a runtime array of image or sampler, `ArrayStrideIdEXT` = `OpConstantSizeOfEXT` (`shader_abi.comp.spv`) | `DescriptorHeapEXT`, `UntypedPointersKHR`; P1 enables `descriptorHeap` and `shaderUntypedPointers`                                                                      |

The D modules meet every row except the last, which P5 does not cover. Five
differences remain, none of them visible to the host or the GPU:

- SPIR-V 1.6 instead of 1.5.
- Signed integer types. dcompute asks for them module-wide, so the root's
  `uint[2]` padding is an `int[2]`, with the same bytes.
- One module per D unit, holding both stages. The build script writes it
  under both of P1's file names.
- `Builtin.vertexIndex` is `VertexIndex`, without Slang's `BaseVertex`
  subtraction. That is equal for P1's draws, which all start at vertex 0.
- The root is copied into a D value and then read. After `-O` the reads
  are the same access chains and loads Slang emits (the
  `*.spvasm` files in `spv/`).

## What was built

| File                        | What                                                                                                                                    |
| --------------------------- | --------------------------------------------------------------------------------------------------------------------------------------- |
| `shaders/bench_quad.d`      | `bench_quad.slang` in D: the root holds a `GlobalPointer!float2` to the corners, the offset, colour and scale                           |
| `shaders/bench_instanced.d` | `bench_instanced.slang`: two pointers in the root, one to an array of 32-byte instance structs                                          |
| `shaders/root_data.d`       | `root_data.slang`: a `@kernel` whose only parameter is `RootBlock!RootData` (a pointer, two `uint`s, `uint[60]`, 256 bytes)             |
| `build.sh`                  | Compiles each unit with the patched `ldc2` for Vulkan 1.4, runs `spirv-val --target-env vulkan1.4 --scalar-block-layout`, writes `spv/` |
| `spv/`                      | The compiled modules and their disassembly                                                                                              |
| `repro/`                    | The two cases that still fail (a pointer stored in pointed-to data, recursive and not)                                                  |
| `results/`                  | Test, benchmark and validation runs                                                                                                     |

The D side of the shader is the same struct the host writes:

```d
struct BenchQuadRoot
{
    GlobalPointer!float2 vertices; // six float2 corners in a GPU heap
    float2 offset;
    float4 color;
    float2 scale;
    uint[2] padding;
}

@_profiles("vulkan1.4") @vertex
Position vertexMain(@builtin(Builtin.vertexIndex) int vertexIndex, RootBlock!BenchQuadRoot root)
{
    const xy = root.vertices[vertexIndex] * root.scale + root.offset;
    …
}
```

In P1 (`../p1-nga-port/`): a `nga.rootData.dShader` test runs the
`root_data` test with the D kernel as the consumer, and the Slang generator
kernel stays. The benchmark now checks the per-draw frame by readback too,
as it already checked the instanced one. Its first argument picks the SPIR-V
directory, so `p1-bench ../p5-d-shaders/spv` runs the D shaders.

### The fork changes

Each change is a local commit on a branch `p5/root-pointers`. None is
pushed. Their entries in the [upstreaming plan](../../../../specs/toolchain/upstreaming.md)
are UL26, UV9 and UV10, all `needs-work`.

| Fork                         | Commit       | What and why                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                       | Test                                                                                                             |
| ---------------------------- | ------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------- |
| LLVM, off `019489a268` (UV9) | `307f460d8b` | `[SPIRV] Name the pointee of a struct's pointer member`. A struct's pointer member is opaque in LLVM, so it became a pointer to bytes. Loading it then needed a cast the legalizer cannot build ("byte layout pointer must come from spv.resource.getpointer"). The frontend now names the pointee in `spirv.MemberPointees`, `!{<struct> poison, i32 <member>, <pointee> poison}`. The struct then holds a typed PhysicalStorageBuffer pointer, and the deduced type of a load from the member agrees with it. A pointee that contains the struct itself keeps the old byte pointer (a forward pointer is needed) | `pointers/physical-storage-buffer-member-pointee.ll` (fails on the pinned LLVM)                                  |
| LLVM (UV10)                  | `fe8a31ae6b` | `[SPIRV] Step a buffer device address by a 32-bit index`. D indexes with `size_t`, so `p[i]` reached the backend as `sext i32 → i64` and needed `Int64`. A GEP sign-extends its indices anyway, so a PhysicalStorageBuffer GEP now takes the 32-bit value itself. A zero-extended index keeps 64 bits. Two existing tests now expect the narrow index                                                                                                                                                                                                                                                              | `pointers/physical-storage-buffer-i32-index.ll` (fails on the pinned LLVM); the SPIR-V suite, 1410 tests, passes |
| LDC, off `f3093152b6` (UL26) | `0681375bfd` | `dcompute: a root block`. `ldc.dcompute.RootBlock!T` is a uniform block at set 0, binding 0, in `T`'s D layout. It may hold `uint`s and `GlobalPointer`s, the latter only under `bufferDeviceAddress`. An entry point takes at most one, with no image beside it. A `@kernel` whose only parameter is a root block reads it from there and is named after the function. Every global pointer's pointee goes to `spirv.MemberPointees`                                                                                                                                                                              | `codegen/vulkan_root_block.d` and `vulkan_root_block_{image,pointer,kernel}.d`                                   |
| LDC                          | `23cc3bb9f1` | Test only: `vulkan_global_pointer_index.d` expects the 32-bit index after UV10                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     | itself; the 44 dcompute and Vulkan lit tests pass                                                                |

In this repository, `sparkles:shaders` gains a `vulkan14` profile
(`vulkan1.4`). It grants what `vulkan13` grants, plus
`bufferDeviceAddress`, and has a unittest. Only entry points that name the
profile are built for it, so no existing shader's output changes, and
`shader-compile`'s pin need not move (`dub test :shaders` and
`dub test :shader-compile` pass). P5's shaders import `ldc.dcompute`
directly. `sparkles.shaders.attributes` does not yet re-export `RootBlock`:
the pinned compiler has no such symbol, so the re-export waits for the
toolchain bump.

## How to run

Building the toolchain takes four steps, each into a local clone or
worktree of your own:

1. Build LLVM from the `p5/root-pointers` branch. Configure with CMake:
   `-DLLVM_TARGETS_TO_BUILD="X86;SPIRV" -DLLVM_ENABLE_ASSERTIONS=ON`,
   Release, and Ninja. Building everything takes about 25 minutes at `-j 7`
   under `ci host-run --mem 7G`. LoopVectorize needs more than 7 GiB at
   `-j 12`.
2. Build LDC's `ldc2` target from its `p5/root-pointers` branch. Configure
   with `-DLLVM_CONFIG=<llvm build>/bin/llvm-config -DLDC_WITH_LLD=OFF`, and
   use the toolchain's `clang-sparkles` and `ldc-binary-1.42.0` from the Nix
   store. It links only with `-lzstd` added to `CMAKE_EXE_LINKER_FLAGS`.
3. Compile the shaders:

   ```bash
   LDC2=<ldc build>/bin/ldc2 ./build.sh
   ```

4. Run the comparison in P1 (`../p1-nga-port`). Select the ICD as P1's
   `run.sh` does:

   ```bash
   SPARKLES_DUB_PASSTHROUGH=1 dub build -c unittest -b unittest --compiler=ldc2 --skip-registry=all -q
   ./build/p1-nga-port-test-unittest -t 1 -i rootData
   SPARKLES_DUB_PASSTHROUGH=1 dub build -c bench -b bench-exe --compiler=ldc2 --skip-registry=all -q
   ./build/p1-bench shaders/spv          # Slang
   ./build/p1-bench ../p5-d-shaders/spv  # D
   ```

## Results

The comparison ran on Mesa 26.2.5. RADV ran five process rounds per shader
language, alternating Slang and D. Lavapipe ran three. Each round is the
median of 15 runs (`results/bench-*.txt`). GPU time is in µs. The table
gives the median of the round medians, with the range across rounds:

| Device   | Path                   | Slang                     | D                         |
| -------- | ---------------------- | ------------------------- | ------------------------- |
| RADV     | per-draw, N = 1000     | 29.5 (22.0–29.6)          | 29.6 (22.2–29.6)          |
| RADV     | per-draw, N = 10 000   | 254.9 (190.2–255.0)       | 255.0 (190.1–255.1)       |
| RADV     | per-draw, N = 100 000  | 1869.2 (1868.8–1869.7)    | 1868.6 (1868.5–1869.3)    |
| RADV     | instanced, N = 1000    | 8.4 (6.3–8.4)             | 8.3 (8.2–8.4)             |
| RADV     | instanced, N = 10 000  | 21.8 (16.3–21.9)          | 21.7 (21.7–21.9)          |
| RADV     | instanced, N = 100 000 | 155.4 (155.3–155.5)       | 155.3 (117.4–155.4)       |
| lavapipe | per-draw, N = 100 000  | 501 018 (469 645–501 666) | 484 187 (446 896–534 725) |
| lavapipe | instanced, N = 100 000 | 21 376 (19 805–21 715)    | 20 682 (20 256–21 104)    |

Both languages show the same two RADV levels: some rounds run at a higher
clock, for Slang and for D alike. CPU recording time does not depend on the
shader and matched P1's (`results/`).

- **Correctness.** `nga.rootData.dShader` passes on both drivers
  (`results/tests-root-data-*.txt`): 6 × 64 lanes, 4 rounds, CPU- and
  GPU-written roots, indirect dispatch. The benchmark's readback checks the colour of every
  visible quad (the last 16 384 drawn) for both paths, at every N, on both
  drivers.
- **Validation** (`results/validation-*-d.txt`). Under the Khronos layer
  1.4.363, with synchronization validation and GPU-AV, the D shaders get
  only `VALIDATION-SETTINGS` and `WARNING-Setting-Limit-Adjusted`. These are
  the same notices P1 recorded for Slang.

## Surprises

- **Most of the work was already in the fork.** Compute kernels already
  received buffer device addresses (UV1's `spirv.physical-storage-buffer`),
  and uniform blocks already had explicit offsets. What was missing was a
  root that a graphics stage can declare, a pointee for a pointer member, and
  a 32-bit index. The probes' crashes came from those three gaps, not from
  missing infrastructure.
- **`Int64` came from D, not from pointers.** D's `p[i]` is
  `p + cast(size_t) i`, so every indexed pointer carried a 64-bit index.
  Slang indexes with 32 bits. UV10 removes `Int64` for signed indices. A
  `uint` sum such as `root.outputIndex + lane` is zero-extended, which a
  32-bit signed index cannot express. `root_data.d` therefore casts it to
  `int`. In SPIR-V, Slang's `uint` index is signed anyway.
- **A root needs no new storage class.** Making it a uniform block in the
  host's own layout was enough: dcompute's D-layout rule is
  `field.offset`, which equals the C layout and therefore satisfies
  `scalarBlockLayout`. The host and the shader can share one struct
  declaration. That is the "one struct shared by CPU and shader code"
  improvement the plan lists after P1–P6, and here it comes for free.
- **A compiler bug the prototype ran into.** A pre-existing one, not fixed
  here: a shader entry point inside an inactive `version` block is still
  analysed. It fails with "function pointers and delegates are not allowed
  in `@compute` code" (reproduced with the pinned `ldc2-vulkan`). The LDC
  tests therefore use one file per error case.
- **`-mdcompute-file-prefix` is relative.** An absolute prefix is appended
  to the working directory, so `build.sh` compiles from its temporary
  directory.

## The work that remains

| What                                              | Size      | Notes                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                               |
| ------------------------------------------------- | --------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Textures and samplers through the descriptor heap | 1–2 weeks | **LLVM:** `SPV_EXT_descriptor_heap` is absent (capability `DescriptorHeapEXT`, built-ins `ResourceHeapEXT` and `SamplerHeapEXT`, `OpConstantSizeOfEXT`, decoration `ArrayStrideIdEXT`), and `SPV_KHR_untyped_pointers` is declared for OpenCL only. It needs an intrinsic such as `llvm.spv.resource.handlefromheap(heap, index)` returning a `spirv.Image`/`spirv.Sampler`, lowered to `OpUntypedVariableKHR` + `OpUntypedAccessChainKHR` + `OpLoad`, as Slang emits. Allowing untyped pointers in Vulkan modules touches type deduction broadly (~600–900 lines with tests). **LDC:** `textureFromHeap!Sampler2D(index)` and `samplerFromHeap(index)`, and lifting the root's no-image rule (~150 lines). Not small enough for P5 |
| A pointer stored in pointed-to data               | 2–4 days  | `repro/pointer_in_pointee.d`: loading `items[i].values` fails, because the byte-offset GEP walk into the pointee ends on the opaque member without consulting `spirv.MemberPointees`. This is UV9's load fix, extended to the walk (~1 day). `repro/linked_list.d`: a recursive type needs `OpTypeForwardPointer` for PhysicalStorageBuffer. The pinned LLVM asserts (`!storageClassRequiresExplictLayout`) in `createNewPtrType` (~2–3 days)                                                                                                                                                                                                                                                                                       |
| Arrays of pointers in a root                      | ½ day     | Only struct members carry a pointee hint; `GlobalPointer!T[4]` would be a byte pointer                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                              |
| Kernels in `shader-compile`                       | 1–2 days  | The build step lists only graphics entry points (the manifest), so P5 compiles with `ldc2` directly. A root `@kernel` should be a manifest entry with a profile                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                     |
| `RootBlock` in `sparkles.shaders.attributes`      | ½ day     | After the toolchain bump: re-export it, and give it a host stand-in, as `UniformBlock` has                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                          |
| Upstream form and the toolchain bump              | 1–2 days  | `fix/*` branches (UV9 and UV10 sit on UV1/UV2, UL26 on UL2, so all are `blocked`/`needs-work` upstream). Then rebase onto `sparkles/main`, push, and move the dlang.nix lock and the Sparkles pin. The shader-compile pin need not move                                                                                                                                                                                                                                                                                                                                                                                                                                                                                             |

<!-- References -->
