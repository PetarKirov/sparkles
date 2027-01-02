// P1's benchmark: one draw and one root for each quad.
#include "rhi.slang"
#include "roots.slang"

ROOT(BenchQuadRoot);

[shader("vertex")]
float4 vertexMain(uint vertex : SV_VertexID) : SV_Position
{
    return float4(root.vertices[vertex] * root.scale + root.offset, 0.0f, 1.0f);
}

[shader("fragment")]
float4 fragmentMain() : SV_Target0
{
    return root.color;
}
