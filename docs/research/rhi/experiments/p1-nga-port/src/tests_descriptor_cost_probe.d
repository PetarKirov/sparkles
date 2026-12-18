/**
P4a: a measurement, not a test. What a descriptor write and a descriptor copy
cost on the CPU, in either binding model: `-c unittest` measures the
descriptor heap (`vkWriteResourceDescriptorsEXT` into a CPU shadow and the
mapped heap), `-c unittest-di` the heap emulation (a `VkImageView` or cached
`VkSampler` and `vkUpdateDescriptorSets` per slot). Medians of 9 passes over
4096 texture slots and 256 sampler slots.

    ./build/p1-nga-port-test-unittest-di -t 1 -i probe.cost
*/
module tests_descriptor_cost_probe;

import core.stdc.stdio : printf;
import core.time : MonoTime;

import tests_common;
import nga;

private ulong nowNs() @system nothrow @nogc => (MonoTime.currTime - MonoTime.zero).total!"nsecs";

private double median(ref double[9] values) @system nothrow @nogc
{
    foreach (i; 1 .. values.length)
        for (size_t j = i; j > 0 && values[j - 1] > values[j]; --j)
        {
            const t = values[j];
            values[j] = values[j - 1];
            values[j - 1] = t;
        }
    return values[4];
}

@("probe.cost.descriptorWritesAndCopies") @system unittest
{
    onBigStack(() {
        Device* device = deviceOrSkip(DeviceDesc(timestampQueryCount: 0));
        enum uint textures = 4096, samplerSlots = 256, passes = 9;
        const desc = TextureDesc(extent: Uint32x3(4, 4, 1), usage: TextureUsage.sampled | TextureUsage.storage);
        TextureHeap heap = createTextureHeap(device, getTextureSizeAlign(device, desc).size);
        Texture* texture = createTexture(device, desc, heap, 0);
        TextureDescriptorHeap* views = createTextureDescriptorHeap(device, 2 * textures);
        SamplerDescriptorHeap* samplers = createSamplerDescriptorHeap(device, 2 * samplerSlots);
        double[9] write, writeStorage, copy, sampler;
        foreach (pass; 0 .. passes)
        {
            auto t0 = nowNs();
            foreach (uint i; 0 .. textures)
                writeTextureDescriptor(views, i, texture, TextureDescriptorType.sampled);
            auto t1 = nowNs();
            foreach (uint i; 0 .. textures)
                writeTextureDescriptor(views, i, texture, TextureDescriptorType.storage);
            auto t2 = nowNs();
            copyTextureDescriptors(views, 0, views, textures, textures);
            auto t3 = nowNs();
            foreach (uint i; 0 .. samplerSlots)
                writeSamplerDescriptor(samplers, i, SamplerDesc(addressU: (i & 1) ? AddressMode.repeat : AddressMode.clampToEdge));
            auto t4 = nowNs();
            write[pass] = cast(double)(t1 - t0) / textures;
            writeStorage[pass] = cast(double)(t2 - t1) / textures;
            copy[pass] = cast(double)(t3 - t2) / textures;
            sampler[pass] = cast(double)(t4 - t3) / samplerSlots;
        }
        printf("PROBE cost on %s (%s): ns per sampled-texture write %.0f, storage-texture write %.0f, "
            ~ "texture copy %.0f, sampler write %.0f\n", getDeviceCaps(device).deviceName,
            usesHeapEmulation(device) ? "heap emulation".ptr : "descriptor heap".ptr,
            median(write), median(writeStorage), median(copy), median(sampler));
        destroySamplerDescriptorHeap(samplers);
        destroyTextureDescriptorHeap(views);
        destroyTexture(texture);
        destroyTextureHeap(heap);
        destroyDevice(device);
    });
}
