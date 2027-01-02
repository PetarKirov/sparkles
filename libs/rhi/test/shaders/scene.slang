// Triangles in clip space, each of the colour of its first corner. An instance
// takes its own vertices, so the records of an indirect draw are told apart by
// their first instance.
#include "rhi.slang"
#include "roots.slang"

ROOT(SceneRoot);

struct Corner
{
    float4 position : SV_Position;
    nointerpolation float4 color : COLOR;
}

[shader("vertex")]
Corner vertexMain(uint vertex : SV_VulkanVertexID, uint instance : SV_VulkanInstanceID)
{
    Corner corner;
    corner.position = root.vertices[vertex + 3 * instance].position;
    corner.color = root.vertices[vertex + 3 * instance].color * root.tint;
    return corner;
}

[shader("fragment")]
float4 fragmentMain(Corner corner) : SV_Target0
{
    return corner.color;
}

struct Two
{
    float4 first : SV_Target0;
    float4 second : SV_Target1;
}

[shader("fragment")]
Two twoTargets(Corner corner)
{
    return { corner.color, corner.color };
}

[shader("fragment")]
uint4 wholeNumbers(Corner corner) : SV_Target0
{
    return asuint(corner.color);
}
