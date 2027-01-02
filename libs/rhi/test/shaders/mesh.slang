// A quad over the lower half of the target in green, from a task and a mesh
// shader.
struct Payload
{
    float top;
}

groupshared Payload payload;

[shader("amplification")]
[numthreads(1, 1, 1)]
void taskMain()
{
    payload.top = 0.0f;
    DispatchMesh(1, 1, 1, payload);
}

struct Corner
{
    float4 position : SV_Position;
}

[shader("mesh")]
[numthreads(1, 1, 1)]
[outputtopology("triangle")]
void meshMain(in payload Payload payload, out indices uint3 triangles[2], out vertices Corner corners[4])
{
    SetMeshOutputCounts(4, 2);
    for (uint i = 0; i < 4; ++i)
        corners[i].position = float4((i & 1) != 0 ? 1 : -1, (i & 2) != 0 ? 1 : payload.top, 0, 1);
    triangles[0] = uint3(0, 2, 1);
    triangles[1] = uint3(1, 2, 3);
}

[shader("fragment")]
float4 fragmentMain() : SV_Target0
{
    return float4(0.0f, 1.0f, 0.0f, 1.0f);
}
