/**
P1's `root_data.slang` in D, from experiment P5 (docs/research/rhi/experiments/
p5-d-shaders): each lane folds the root's sixty values into its seed and writes
the result through the root's buffer device address.

`root_data_d.comp.spv` beside it is P5's. It needs the LDC of that experiment,
whose dcompute has `RootBlock`:

---
ldc2 -c -m64 -O --mdcompute-targets=vulkan-140 -mdcompute-file-prefix=root_data_d root_data_d.d \
    -capabilities=shader:shader,vertexStage,fragmentStage,uniformBlocks,pushConstants,intVertexInputs,bufferDeviceAddress
---
*/
@compute(CompileFor.deviceOnly) module root_data;

import ldc.dcompute;

pragma(LDC_intrinsic, "llvm.spv.thread.id.i32")
int globalInvocationId(int dimension) @safe pure nothrow @nogc;

/// `RootData` of `root_data_shared.h` (256 bytes).
struct RootData
{
    GlobalPointer!uint output;
    uint outputIndex;
    uint seed;
    uint[60] values;
}

static assert(RootData.sizeof == 256 && RootData.values.offsetof == 16);

@kernel([64, 1, 1]) void computeMain(RootBlock!RootData root)
{
    const lane = cast(uint) globalInvocationId(0);
    uint result = root.seed + lane;
    static foreach (i; 0 .. 60)
        result = (result * 33u) ^ root.values[i];
    // A signed 32-bit index, as Slang's `uint` index is in SPIR-V (an access
    // chain's indices are signed): `size_t` arithmetic would need `Int64`.
    root.output[cast(int) (root.outputIndex + lane)] = result;
}
