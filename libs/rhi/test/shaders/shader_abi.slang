// P1's: copies every kind of field through a pointer, and samples a texture and
// a sampler that differ from lane to lane.
#include "rhi.slang"
#include "roots.slang"

ROOT(ShaderAbiRoot);

[numthreads(4, 1, 1)]
void computeMain(uint lane : SV_GroupIndex)
{
    root.output[lane].scalar = root.scalar;
    for (uint i = 0; i < 3; ++i)
    {
        root.output[lane].vector[i] = root.vector[i];
        root.output[lane].columns[i] = root.columns[i];
        root.output[lane].transformed[i] = dot(root.columns[i], float4(2, 3, 5, 0));
    }
    root.output[lane].color = root.color;
    let texture = textureAt<Texture2D<float4>>(NonUniformResourceIndex(root.textureBase + lane));
    let sampler = samplerAt(NonUniformResourceIndex(root.samplerBase + lane));
    root.sampled[lane] = texture.SampleLevel(sampler, float2(1.25f, 0.5f), 0.0f);
}
