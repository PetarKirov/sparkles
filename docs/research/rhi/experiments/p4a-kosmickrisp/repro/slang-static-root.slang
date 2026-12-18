// Slang 2026.20: a `static const` global initialized by dereferencing a
// physical-storage-buffer pointer (which slangc accepts, though it rejects the
// same initializer for a `static const Ptr<T>` as not a compile-time constant)
// emits invalid SPIR-V under -fvk-use-c-layout. A dynamic index into an array
// inside the pointed-to struct indexes the C-layout array wrapper
// (`_Array_c_uint4`) without its member index:
//   error: The <id> passed to OpAccessChain to index '…' into a structure must be an OpConstant.
//
//   slangc slang-static-root.slang -target spirv -profile spirv_1_5 -emit-spirv-directly \
//       -entry computeMain -stage compute -fvk-use-c-layout -o /tmp/out.spv
//   spirv-val --target-env vulkan1.3 --scalar-block-layout /tmp/out.spv
//
// `static Ptr<Root> root = (Root*)push.root;` compiles and validates; it is
// what ../../p1-nga-port/shaders/include-di/NoGraphicsAPI/shader.slang uses.
struct Push { uint64_t root; };
[[vk::push_constant]] ConstantBuffer<Push> push;
struct Data { uint values[4]; };
struct Root { Data* destination; };
static const Root root = *((Root*)push.root);

[numthreads(1, 1, 1)]
void computeMain(uint index : SV_DispatchThreadID)
{
    for (uint i = 0; i < 4; ++i)
        root.destination[index].values[i] = i;
}
