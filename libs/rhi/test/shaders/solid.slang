// P1's: a triangle over the whole target, in red, with no root.
[shader("vertex")]
float4 vertexMain(uint index : SV_VertexID) : SV_Position
{
    return float4(float2((index << 1) & 2, index & 2) * 2.0f - 1.0f, 0.0f, 1.0f);
}

[shader("fragment")]
float4 fragmentMain() : SV_Target0
{
    return float4(1.0f, 0.0f, 0.0f, 1.0f);
}
