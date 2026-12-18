#include <NoGraphicsAPI/shader.slang>
#include "bench_quad_shared.h"

GPU_ROOT(BenchQuadRoot, root);

[shader("vertex")]
float4 vertexMain(uint vertex_index : SV_VertexID) : SV_Position
{
    const float2 corner = root.vertices[vertex_index];
    return float4(corner * root.scale + root.offset, 0.0f, 1.0f);
}

[shader("fragment")]
float4 fragmentMain() : SV_Target0
{
    return root.color;
}
