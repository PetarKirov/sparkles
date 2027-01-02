// P1's benchmark: one draw of all the quads.
#include "rhi.slang"
#include "roots.slang"

ROOT(BenchInstancedRoot);

struct Varyings
{
    float4 position : SV_Position;
    float4 color : COLOR0;
};

[shader("vertex")]
Varyings vertexMain(uint vertex : SV_VertexID, uint instance : SV_VulkanInstanceID)
{
    Varyings v;
    v.position = float4(root.vertices[vertex] * root.scale + root.instances[instance].offset, 0.0f, 1.0f);
    v.color = root.instances[instance].color;
    return v;
}

[shader("fragment")]
float4 fragmentMain(float4 color : COLOR0) : SV_Target0
{
    return color;
}
