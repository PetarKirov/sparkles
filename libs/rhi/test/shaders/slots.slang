// Uses one slot of the texture heap, as `SlotUse` says.
#include "rhi.slang"
#include "roots.slang"

ROOT(SlotsRoot);

[numthreads(1, 1, 1)]
void computeMain()
{
    switch (root.use)
    {
    case 0:
        root.output[0] = textureAt<Texture2D<float4>>(root.slot).Load(int3(0, 0, 0));
        break;
    case 1:
        root.output[0] = textureAt<Texture2D<float4>>(root.slot).SampleLevel(samplerAt(root.sampler),
            float2(0.5f, 0.5f), root.value.x); // at that level
        break;
    case 2:
        root.output[0] = textureAt<RWTexture2D<float4>>(root.slot)[uint2(0, 0)];
        break;
    case 3:
        textureAt<RWTexture2D<float4>>(root.slot)[uint2(0, 0)] = root.value;
        break;
    case 4:
        root.output[0] = asfloat(textureAt<Texture2D<uint4>>(root.slot).Load(int3(0, 0, 0)));
        break;
    case 5:
        textureAt<RWTexture2D<uint4>>(root.slot)[uint2(0, 0)] = asuint(root.value);
        break;
    }
}
