#include <NoGraphicsAPI/shader.slang>
#include "bench_instanced_shared.h"

GPU_ROOT(BenchInstancedRoot, root);

struct VertexOutput
{
    float4 position : SV_Position;
    float4 color : COLOR0;
};

[shader("vertex")]
VertexOutput vertexMain(uint vertex_index : SV_VertexID, uint instance_index : SV_InstanceID)
{
    const BenchInstance instance = root.instances[instance_index];
    const float2 corner = root.vertices[vertex_index];
    VertexOutput output;
    output.position = float4(corner * root.scale + instance.offset, 0.0f, 1.0f);
    output.color = instance.color;
    return output;
}

[shader("fragment")]
float4 fragmentMain(float4 color : COLOR0) : SV_Target0
{
    return color;
}
